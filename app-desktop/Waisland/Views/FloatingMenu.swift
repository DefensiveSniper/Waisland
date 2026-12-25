import AppKit
import SwiftUI

/// 全应用共用的自绘菜单:一个不抢焦点的悬浮小窗口,主窗口、灵动岛、设置页和弹窗里都能弹,
/// 靠近窗口边也不会被裁掉。文字选区和输入焦点留在原处,菜单项点下去才能作用到它们。
///
/// 所在窗口永远不成为 key,SwiftUI 的悬停和首次点击不可靠:指针、滚轮和键盘都由这里接,
/// `DeskMenu` 只负责按状态画出来。
@MainActor
final class FloatingMenu {
    struct Placement {
        /// 先往哪边展开:`.leading` 向右,`.trailing` 向左(只有左侧面板用)
        var align: DropdownMenu.Alignment = .leading
        var minWidth: CGFloat = 0
    }

    private static var current: FloatingMenu?
    private nonisolated static let margin: CGFloat = 8
    private nonisolated static let maxHeight: CGFloat = 460
    /// 上下都挤时至少留这么高,里面可以滚
    private nonisolated static let minHeight: CGFloat = 120
    /// 右键那一点没有宽高,菜单贴着指针
    private nonisolated static let pointerGap: CGFloat = 2
    private static let duration: TimeInterval = 0.12
    private static let slide: CGFloat = 5
    private static let scrollToClose: CGFloat = 8
    /// 右键按住超过这么久才算拖选,手抖的一次点击不会把菜单带走
    private static let dragHold: CFTimeInterval = 0.25

    private let token: UUID
    private var items: [DeskMenuItem]
    private var spans: [DeskMenu.RowSpan]
    private let state = FloatingMenuState()
    private let panel: FloatingMenuPanel
    private let side: DropdownMenu.Edge
    private var contentHeight: CGFloat
    private weak var host: NSWindow?
    private let onClose: (() -> Void)?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var closed = false
    /// 右键还按着:可以一路拖到某一项再松手
    private var rightHeld = false
    private var pressPoint = NSPoint.zero
    private var pressedAt: CFTimeInterval = 0
    private var dragged = false
    /// 菜单外累计滚动的距离
    private var outsideScroll: CGFloat = 0

    /// 弹出菜单,同时收起上一个。`anchor` 是屏幕坐标:按钮的边框,或右键的那一点(宽高为 0)。
    @discardableResult
    static func present(_ items: [DeskMenuItem], anchor: NSRect, host: NSWindow?,
                        placement: Placement = Placement(), token: UUID = UUID(),
                        onClose: (() -> Void)? = nil) -> UUID {
        current?.close()
        guard items.contains(where: { !$0.isHeader }) else {
            onClose?()
            return token
        }
        let menu = FloatingMenu(items: items, anchor: anchor, host: host, placement: placement,
                                token: token, onClose: onClose)
        current = menu
        menu.show()
        return token
    }

    static func dismiss() { current?.close() }

    /// 菜单开着时换内容(如下载进度);同位置的行沿用旧 id,高亮不跳
    static func update(_ items: [DeskMenuItem], token: UUID) {
        guard let menu = current, menu.token == token, !menu.closed else { return }
        menu.replace(items)
    }

    static func dismiss(token: UUID) {
        if current?.token == token { current?.close() }
    }

    static func owns(_ window: NSWindow?) -> Bool {
        guard let window, let panel = current?.panel else { return false }
        return window === panel
    }

    /// 默认依次试右下、右上、左下、左上;左侧面板依次试左下、左上、右下、右上。按屏幕边缘算放不放得下。
    nonisolated static func frame(contentSize: CGSize, anchor: NSRect, placement: Placement,
                                  visible: NSRect) -> (frame: NSRect, side: DropdownMenu.Edge) {
        let gap = anchor.height == 0 ? pointerGap : DropdownMenu.gap
        let above = visible.maxY - anchor.maxY - gap - margin
        let below = anchor.minY - visible.minY - gap - margin
        let side = DropdownMenu.side(prefer: .below, needed: min(contentSize.height, maxHeight),
                                     above: above, below: below)
        let room = side == .above ? above : below
        let height = min(contentSize.height, maxHeight, max(room, minHeight), visible.height - margin * 2)
        var y = side == .above ? anchor.maxY + gap : anchor.minY - gap - height
        y = min(max(y, visible.minY + margin), visible.maxY - margin - height)

        let width = contentSize.width
        let lowest = visible.minX + margin
        let highest = visible.maxX - margin - width
        var x: CGFloat
        switch placement.align {
        case .trailing:
            x = anchor.maxX - width
            if x < lowest { x = anchor.minX }
        case .leading:
            x = anchor.minX
            if x > highest { x = anchor.maxX - width }
        }
        x = min(max(x, lowest), highest)
        return (NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height), side)
    }

    private init(items: [DeskMenuItem], anchor: NSRect, host: NSWindow?, placement: Placement,
                 token: UUID, onClose: (() -> Void)?) {
        self.items = items
        self.token = token
        self.host = host
        self.onClose = onClose
        spans = DeskMenu.rowSpans(items)
        contentHeight = DeskMenu.contentHeight(items)

        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? host?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? anchor.insetBy(dx: -2_000, dy: -2_000)
        let size = CGSize(width: DeskMenu.width(items, atLeast: placement.minWidth), height: contentHeight)
        let placed = Self.frame(contentSize: size, anchor: anchor, placement: placement, visible: visible)
        side = placed.side

        panel = FloatingMenuPanel(contentRect: placed.frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = NSWindow.Level(rawValue: max((host?.level.rawValue ?? 0) + 1, NSWindow.Level.popUpMenu.rawValue))

        let bounds = NSRect(origin: .zero, size: placed.frame.size)
        let container = NSView(frame: bounds)
        state.items = items
        state.size = bounds.size
        let content = NSHostingView(rootView: FloatingMenuContent(state: state))
        content.sizingOptions = []
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        container.addSubview(content)
        let input = FloatingMenuInput(frame: bounds)
        input.autoresizingMask = [.width, .height]
        container.addSubview(input)
        panel.contentView = container
        input.owner = self
    }

    private func show() {
        let target = panel.frame
        let dy = side == .above ? -Self.slide : Self.slide   // 从锚点那一侧滑出来
        panel.setFrame(target.offsetBy(dx: 0, dy: dy), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        rightHeld = NSEvent.pressedMouseButtons & 0b10 != 0
        pressPoint = NSEvent.mouseLocation
        pressedAt = CACurrentMediaTime()
        observe()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
        DispatchQueue.main.async { [weak panel] in panel?.invalidateShadow() }
    }

    private func observe() {
        // 右键按下由 ContextMenuRouter 统一处理:它先收起这个菜单,再决定新菜单弹什么
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .otherMouseDown], handler: { [weak self] event in
            guard let self, event.window !== self.panel else { return event }
            self.close()
            return nil   // 这一下只用来收起菜单,同系统菜单
        }) { monitors.append(local) }
        if let drag = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDragged, .rightMouseUp], handler: { [weak self] event in
            guard let self, self.rightHeld else { return event }
            self.trackRightButton(event.type)
            return nil
        }) { monitors.append(drag) }
        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            guard let self, event.window !== self.panel else { return event }
            // 触控板双指右键会带来没有位移的滚动事件,抬手时还有几点抖动:真的滚起来才收起
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            self.outsideScroll += (abs(event.scrollingDeltaX) + abs(event.scrollingDeltaY)) * scale
            if self.outsideScroll > Self.scrollToClose { self.close() }
            return event
        }) { monitors.append(scroll) }
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event.keyCode) ? nil : event
        }) { monitors.append(keys) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            self?.close()
        }) { monitors.append(global) }

        let center = NotificationCenter.default
        let closeMenu: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                            queue: .main, using: closeMenu))
        guard let host else { return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification] {
            observers.append(center.addObserver(forName: name, object: host, queue: .main, using: closeMenu))
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        panel.orderOut(nil)
        if Self.current === self { Self.current = nil }
        onClose?()
    }

    private func replace(_ newItems: [DeskMenuItem]) {
        var next = newItems
        for index in next.indices where index < items.count { next[index].id = items[index].id }
        items = next
        spans = DeskMenu.rowSpans(next)
        contentHeight = DeskMenu.contentHeight(next)
        var frame = panel.frame
        let size = CGSize(width: max(frame.width, DeskMenu.width(next)), height: min(contentHeight, Self.maxHeight))
        // 只在尺寸变了才挪窗口:弹出动画还在飞时裸 setFrame 会和它打架
        if size != frame.size {
            if side == .below { frame.origin.y = frame.maxY - size.height }
            frame.size = size
            panel.setFrame(frame, display: true)
            state.size = size
        }
        state.items = next
        setScroll(state.scroll)
        if let id = state.highlighted, !next.contains(where: { $0.id == id }) { state.highlighted = nil }
    }

    private func activate(_ id: UUID, x: CGFloat? = nil) {
        guard let item = items.first(where: { $0.id == id }), !item.isHeader else { return }
        let action = DeskMenu.action(for: item, pointerX: state.hovered == id ? x : nil, width: state.size.width)
        close()
        DispatchQueue.main.async { action() }
    }

    // MARK: 指针

    /// `y` 从菜单窗口顶边往下量
    fileprivate func pointerMoved(y: CGFloat?) {
        let next = y.flatMap(itemID(y:))
        if state.highlighted != next { state.highlighted = next }
        if state.hovered != next { state.hovered = next }
    }

    fileprivate func pointerReleased(at point: NSPoint) {
        if let id = itemID(y: point.y) { activate(id, x: point.x) }
    }

    fileprivate func scrolled(_ event: NSEvent, y: CGFloat) {
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        setScroll(state.scroll - step)
        pointerMoved(y: y)
    }

    private func itemID(y: CGFloat) -> UUID? {
        let target = y + state.scroll
        return spans.first { !$0.item.isHeader && target >= $0.top && target < $0.bottom }?.item.id
    }

    private func setScroll(_ value: CGFloat) {
        let clamped = min(max(value, 0), max(contentHeight - panel.frame.height, 0))
        if abs(state.scroll - clamped) > 0.25 { state.scroll = clamped }
    }

    private func trackRightButton(_ type: NSEvent.EventType) {
        let point = NSEvent.mouseLocation
        if hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 4 { dragged = true }
        let frame = panel.frame
        let y = frame.contains(point) ? frame.maxY - point.y : nil
        if type == .rightMouseDragged {
            pointerMoved(y: y)
            return
        }
        rightHeld = false
        guard dragged, CACurrentMediaTime() - pressedAt > Self.dragHold else { return }   // 点一下就松手:菜单留着等选
        if let id = y.flatMap(itemID(y:)) { activate(id, x: point.x - frame.minX) } else { close() }
    }

    // MARK: 键盘

    /// 返回 true 表示这个键归菜单
    private func handleKey(_ code: UInt16) -> Bool {
        switch code {
        case 53:
            close()
            return true
        case 125:
            moveHighlight(1)
            return true
        case 126:
            moveHighlight(-1)
            return true
        case 36, 76, 49:
            if let id = state.highlighted { activate(id) }
            return true
        default:
            close()   // 接着打字:菜单收起,字照常进输入框
            return false
        }
    }

    private func moveHighlight(_ step: Int) {
        let rows = spans.filter { !$0.item.isHeader }
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.item.id == state.highlighted }
        let next = index.map { ($0 + step + rows.count) % rows.count } ?? (step > 0 ? 0 : rows.count - 1)
        state.hovered = nil
        state.highlighted = rows[next].item.id
        let height = panel.frame.height
        if rows[next].top - DeskMenu.padding < state.scroll {
            setScroll(rows[next].top - DeskMenu.padding)
        } else if rows[next].bottom + DeskMenu.padding > state.scroll + height {
            setScroll(rows[next].bottom + DeskMenu.padding - height)
        }
    }
}

@MainActor
private final class FloatingMenuState: ObservableObject {
    @Published var items: [DeskMenuItem] = []
    @Published var size: CGSize = .zero
    @Published var highlighted: UUID?
    @Published var hovered: UUID?
    @Published var scroll: CGFloat = 0
}

private struct FloatingMenuContent: View {
    @ObservedObject var state: FloatingMenuState

    var body: some View {
        DeskMenu(items: state.items, highlighted: state.highlighted, hovered: state.hovered, size: state.size, scroll: state.scroll,
                 castsShadow: false)
    }
}

private final class FloatingMenuPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 盖在菜单上的透明层:接指针与滚轮,把位置换成「离菜单顶边多远」
private final class FloatingMenuInput: NSView {
    weak var owner: FloatingMenu?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate,
                                                                   .activeAlways, .inVisibleRect],
                                           owner: self))
        }
    }

    private func y(_ event: NSEvent) -> CGFloat { convert(event.locationInWindow, from: nil).y }

    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    override func mouseEntered(with event: NSEvent) {
        NSCursor.arrow.set()
        owner?.pointerMoved(y: y(event))
    }

    override func mouseMoved(with event: NSEvent) {
        NSCursor.arrow.set()
        owner?.pointerMoved(y: y(event))
    }

    override func mouseExited(with event: NSEvent) { owner?.pointerMoved(y: nil) }
    override func mouseDown(with event: NSEvent) { owner?.pointerMoved(y: y(event)) }
    override func mouseDragged(with event: NSEvent) { owner?.pointerMoved(y: y(event)) }
    override func mouseUp(with event: NSEvent) { owner?.pointerReleased(at: convert(event.locationInWindow, from: nil)) }
    override func rightMouseDown(with event: NSEvent) { owner?.pointerMoved(y: y(event)) }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
    override func scrollWheel(with event: NSEvent) { owner?.scrolled(event, y: y(event)) }
}
