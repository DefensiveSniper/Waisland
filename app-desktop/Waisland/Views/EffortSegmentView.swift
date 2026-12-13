import AppKit

/// 推理强度档位条:default | low medium high xhigh max 六段等宽,default 与后五段之间一条竖线,
/// 选中块在段间滑动。点哪段选哪段;按住拖动时选中块跟手,松手吸附到最近一档;悬停的段铺一层浅底。
/// 由 `EffortPopover` 承载。选中块、悬停底与文字都是图层,动画由渲染服务驱动。
final class EffortSegmentView: NSView {
    /// 各段对应的存储值:default 存空串
    static let values = [""] + EffortCatalog.levels
    static let titles = [EffortCatalog.defaultLabel] + EffortCatalog.levels

    static let segmentWidth: CGFloat = 62
    static let height: CGFloat = 32
    private static let knobInset: CGFloat = 3

    private let onSelect: (String) -> Void
    /// 选定后调用(浮层据此收起)
    var onFinish: (() -> Void)?
    private var index: Int
    private var hovered: Int?
    private var dragging = false

    private let track = CALayer()
    private let divider = CALayer()
    private let hover = CALayer()
    private let knob = CALayer()
    private var labels: [CATextLayer] = []

    init(current: String, onSelect: @escaping (String) -> Void) {
        self.onSelect = onSelect
        self.index = Self.values.firstIndex(of: EffortCatalog.effective(current)) ?? 0
        super.init(frame: NSRect(x: 0, y: 0, width: Self.segmentWidth * CGFloat(Self.values.count),
                                 height: Self.height))
        wantsLayer = true
        buildLayers()
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("推理强度")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // MARK: 几何

    private func segmentRect(_ i: Int) -> NSRect {
        NSRect(x: Self.segmentWidth * CGFloat(i), y: 0, width: Self.segmentWidth, height: Self.height)
    }

    /// 选中块与悬停底同形:段内缩 3pt 的胶囊,与外面的档位条同心
    private func pillFrame(centerX: CGFloat) -> NSRect {
        let w = Self.segmentWidth - Self.knobInset * 2
        let lo = segmentRect(0).midX, hi = segmentRect(Self.values.count - 1).midX
        let x = min(max(centerX, lo), hi)
        return NSRect(x: x - w / 2, y: Self.knobInset, width: w, height: Self.height - Self.knobInset * 2)
    }

    private func segmentIndex(_ x: CGFloat) -> Int {
        min(max(Int((x / Self.segmentWidth).rounded(.down)), 0), Self.values.count - 1)
    }

    // MARK: 图层

    private func buildLayers() {
        guard let root = layer else { return }
        track.frame = bounds
        track.cornerRadius = Self.height / 2
        root.addSublayer(track)

        let pillRadius = (Self.height - Self.knobInset * 2) / 2
        hover.cornerRadius = pillRadius
        hover.opacity = 0
        hover.frame = pillFrame(centerX: segmentRect(index).midX)
        root.addSublayer(hover)

        knob.cornerRadius = pillRadius
        knob.shadowOpacity = 0.3
        knob.shadowRadius = 1.5
        knob.shadowOffset = CGSize(width: 0, height: 1)
        knob.frame = pillFrame(centerX: segmentRect(index).midX)
        root.addSublayer(knob)

        let first = segmentRect(1)
        divider.frame = NSRect(x: first.minX - 0.5, y: first.midY - 8, width: 1, height: 16)
        root.addSublayer(divider)

        let lineHeight = ceil(NSFont.systemFont(ofSize: 12).boundingRectForFont.height)
        for (i, title) in Self.titles.enumerated() {
            let text = CATextLayer()
            text.string = title
            text.fontSize = 12
            text.alignmentMode = .center
            let seg = segmentRect(i)
            text.frame = NSRect(x: seg.minX, y: seg.midY - lineHeight / 2 + 1, width: seg.width, height: lineHeight)
            root.addSublayer(text)
            labels.append(text)
        }
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        labels.forEach { $0.contentsScale = scale }
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// 颜色按当前外观解析。选中段加粗、全不透明;悬停段比其余段亮一档。
    private func applyColors(selected: Int? = nil) {
        let selected = selected ?? index
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
            divider.backgroundColor = NSColor.labelColor.withAlphaComponent(0.22).cgColor
            hover.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            knob.backgroundColor = NSColor.labelColor.withAlphaComponent(0.16).cgColor
            for (i, text) in labels.enumerated() {
                let on = i == selected
                text.font = NSFont.systemFont(ofSize: 12, weight: on ? .semibold : .regular)
                let color: NSColor = on ? .labelColor
                    : (i == hovered && !dragging ? NSColor.labelColor.withAlphaComponent(0.85) : .secondaryLabelColor)
                text.foregroundColor = color.cgColor
            }
            CATransaction.commit()
        }
        setAccessibilityValue(Self.titles[selected])
    }

    private func moveKnob(centerX: CGFloat, animated: Bool) {
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        knob.frame = pillFrame(centerX: centerX)
        CATransaction.commit()
    }

    /// 悬停底:落在悬停的那一段;悬停在选中段上、拖动中或移出时淡掉。
    private func setHovered(_ i: Int?) {
        hovered = i
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        if let i, i != index, !dragging {
            if hover.opacity == 0 {
                CATransaction.setDisableActions(true)          // 从无到有:就地出现,不从上一个位置滑过来
                hover.frame = pillFrame(centerX: segmentRect(i).midX)
                CATransaction.commit()
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.12)
            } else {
                hover.frame = pillFrame(centerX: segmentRect(i).midX)
            }
            hover.opacity = 1
        } else {
            hover.opacity = 0
        }
        CATransaction.commit()
        applyColors()
    }

    // MARK: 鼠标与光标

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                 .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    /// 档位面板浮在输入框上方:自己接管光标,不让下层输入框的 I 形光标透上来
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
        setHovered(segmentIndex(convert(event.locationInWindow, from: nil).x))
    }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        setHovered(segmentIndex(convert(event.locationInWindow, from: nil).x))
    }

    override func mouseExited(with event: NSEvent) { setHovered(nil) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        dragging = true
        setHovered(nil)
        let i = segmentIndex(x)
        moveKnob(centerX: segmentRect(i).midX, animated: true)
        applyColors(selected: i)
    }

    override func mouseDragged(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        moveKnob(centerX: x, animated: false)          // 拖动时跟手
        applyColors(selected: segmentIndex(x))
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        commit(segmentIndex(convert(event.locationInWindow, from: nil).x), finish: true)
    }

    /// 吸附到该档并写回选择;`finish` 时等滑块落定再收起浮层。
    func commit(_ i: Int, finish: Bool) {
        index = min(max(i, 0), Self.values.count - 1)
        moveKnob(centerX: segmentRect(index).midX, animated: true)
        applyColors()
        onSelect(Self.values[index])
        guard finish else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.onFinish?() }
    }

    /// 键盘左右移一档(不收起)
    func step(_ delta: Int) { commit(index + delta, finish: false) }

    // MARK: 辅助功能

    override func accessibilityPerformIncrement() -> Bool { step(1); return true }
    override func accessibilityPerformDecrement() -> Bool { step(-1); return true }
}

/// 推理强度浮层:居中弹在 effort 胶囊上方(上方放不下才朝下),玻璃底,外框圆角与里面的档位条同心。
///
/// 不用系统菜单:菜单的圆角与内边距由系统决定,对不齐里面的胶囊;菜单窗口也不接管光标,
/// 下层输入框的 I 形光标会透上来。行为与下拉菜单一致:淡入并从胶囊一侧滑出 6pt,
/// 点外面、按 Esc、应用切走或宿主窗口变动时收起;再点一次胶囊也是收起。
@MainActor
final class EffortPopover {
    private static var current: EffortPopover?
    /// 档位条四周留白:外框圆角 = 档位条圆角 + 留白,两层同心
    private static let padding: CGFloat = 6
    private static let duration: TimeInterval = 0.16
    private static let slide: CGFloat = 6

    private let panel: NSPanel
    private let segments: EffortSegmentView
    private weak var anchor: NSView?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    static func present(from anchor: NSView, current: String, onSelect: @escaping (String) -> Void) {
        Self.current?.close()
        let popover = EffortPopover(anchor: anchor, current: current, onSelect: onSelect)
        Self.current = popover
        popover.show()
    }

    private init(anchor: NSView, current: String, onSelect: @escaping (String) -> Void) {
        self.anchor = anchor
        segments = EffortSegmentView(current: current, onSelect: onSelect)
        let p = Self.padding
        let size = NSSize(width: segments.frame.width + p * 2, height: segments.frame.height + p * 2)
        let radius = EffortSegmentView.height / 2 + p

        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        if let host = anchor.window {
            panel.appearance = host.effectiveAppearance
            panel.level = NSWindow.Level(rawValue: max(host.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue))
        }

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        segments.setFrameOrigin(NSPoint(x: p, y: p))
        container.addSubview(segments)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: container.frame)
            glass.cornerRadius = radius
            glass.contentView = container
            panel.contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: container.frame)
            effect.material = .menu
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = true
            effect.addSubview(container)
            panel.contentView = effect
        }
        segments.onFinish = { [weak self] in self?.close() }
    }

    private func show() {
        guard let anchor, let host = anchor.window else { return }
        let rect = host.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let size = panel.frame.size
        let screen = (host.screen ?? NSScreen.main)?.visibleFrame ?? rect.insetBy(dx: -10_000, dy: -10_000)
        let side = DropdownMenu.side(prefer: .above, needed: size.height + DropdownMenu.gap,
                                     above: screen.maxY - rect.maxY, below: rect.minY - screen.minY)
        // 居中对齐胶囊,贴屏幕边时往里收
        let x = min(max(rect.midX - size.width / 2, screen.minX + 8), screen.maxX - 8 - size.width)
        let y = side == .above ? rect.maxY + DropdownMenu.gap : rect.minY - DropdownMenu.gap - size.height
        let frame = NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)

        let dy = side == .above ? -Self.slide : Self.slide   // 从胶囊那一侧滑出
        panel.setFrame(frame.offsetBy(dx: 0, dy: dy), display: false)
        panel.alphaValue = 0
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(frame, display: true)
        }
        observe(host)
    }

    private func observe(_ host: NSWindow) {
        // 监视器回调不在主线程隔离里声明:只把窗口号、坐标、键码这些值带进主线程判断
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: mouseDown, handler: { [weak self] event in
            let window = event.windowNumber, location = event.locationInWindow
            let swallow = MainActor.assumeIsolated { self?.handleMouseDown(window: window, at: location) ?? false }
            return swallow ? nil : event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let code = event.keyCode
            let consumed = MainActor.assumeIsolated { self?.handleKey(code) ?? false }
            return consumed ? nil : event
        }) { monitors.append(keys) }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            observers.append(center.addObserver(forName: name, object: host, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        }
    }

    /// 点在浮层里照常处理;点在外面就收起。点的正是 effort 胶囊时吞掉这一下(返回 true),
    /// 免得它松手又弹出来。
    private func handleMouseDown(window: Int, at location: NSPoint) -> Bool {
        if window == panel.windowNumber { return false }
        let onAnchor: Bool = {
            guard let anchor, let host = anchor.window, host.windowNumber == window else { return false }
            return anchor.bounds.contains(anchor.convert(location, from: nil))
        }()
        close()
        return onAnchor
    }

    /// Esc 与回车收起,左右方向键移一档;返回 true 表示吞掉这次按键
    private func handleKey(_ code: UInt16) -> Bool {
        switch code {
        case 53, 36, 76: close(); return true
        case 123: segments.step(-1); return true
        case 124: segments.step(1); return true
        default: return false
        }
    }

    func close() {
        guard Self.current === self else { return }
        Self.current = nil
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        let panel = self.panel
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.1
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }
}
