import AppKit
import SwiftUI

/// 右侧面板停靠尺寸常量与夹取公式；布局、拖拽、放大与回弹均由 `DesktopWindowContentView` 驱动。
enum DesktopRightDock {
    static let widthKey = "desktop.rightPanel.width"
    static let defaultWidth: Double = 460
    static let minWidth: CGFloat = 320
    /// 页面至少排这么宽(输入框的按钮与边距最少要 354):再往左拖,面板盖上去
    static let minContentWidth: CGFloat = 360
    /// 拖到页面只露出这么宽就放大
    static let maximizeBelow: CGFloat = 160
    /// 放大后不松手,拖回到页面露出这么宽才还原:比放大线宽一截,在线附近晃不会来回切
    static let restoreAbove: CGFloat = 210
    static let snapBack = 0.18
    /// 还没量到窗宽的那一帧先夹在这里
    private static let unmeasuredLimit: CGFloat = 720

    /// 布局里占的宽:不低于 `minWidth`,给侧边栏(收起时不占)与页面的最窄宽度让出位置。
    static func clampedWidth(_ proposed: CGFloat, windowWidth: CGFloat = 0,
                             leading: CGFloat = DesktopSidebar.width) -> CGFloat {
        let upper = windowWidth > 0 ? max(minWidth, windowWidth - leading - minContentWidth) : unmeasuredLimit
        return min(max(proposed, minWidth), upper)
    }
}

/// 分隔线拖动区:光标区常驻左右箭头,按住拖动时按屏幕坐标报水平位移。
final class EdgeView: NSView {
    var onBegin: () -> Void = {}
    var onDrag: (CGFloat) -> Void = { _ in }
    var onEnd: () -> Void = {}
    private var startX: CGFloat?
    private nonisolated(unsafe) var pointerMonitor: Any?
    /// 指针上一刻不在拖动区上
    private var wasElsewhere = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 悬停的移动不再交给底下的面板内容:编辑器、网页收到移动就把光标改回自己的
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removePointerMonitor()
        guard window != nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .cursorUpdate]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            guard !self.isHiddenOrHasHiddenAncestor, self.pointerIsHere else {
                self.wasElsewhere = true
                return event
            }
            NSCursor.resizeLeftRight.set()
            guard self.wasElsewhere, event.type == .mouseMoved else { return nil }
            // 刚从别处移进来:放行这一下,别的视图才知道悬停结束;它们改了光标,下一拍再设回来
            self.wasElsewhere = false
            DispatchQueue.main.async { [weak self] in
                if self?.pointerIsHere == true { NSCursor.resizeLeftRight.set() }
            }
            return event
        }
    }

    deinit {
        if let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func removePointerMonitor() {
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
    }

    /// 指针正落在拖动区上,没被菜单之类盖住
    private var pointerIsHere: Bool {
        guard let window, let content = window.contentView else { return false }
        let point = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(point, from: nil)) else { return false }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point) === self
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect],
                                           owner: self))
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    private func screenX(_ event: NSEvent) -> CGFloat {
        window?.convertPoint(toScreen: event.locationInWindow).x ?? event.locationInWindow.x
    }

    override func mouseDown(with event: NSEvent) {
        startX = screenX(event)
        NSCursor.resizeLeftRight.set()
        onBegin()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX else { return }
        NSCursor.resizeLeftRight.set()
        onDrag(screenX(event) - startX)
    }

    override func mouseUp(with event: NSEvent) {
        guard startX != nil else { return }
        startX = nil
        onEnd()
        window?.invalidateCursorRects(for: self)
    }
}

/// 面板盖住页面时，露出来的那截页面变暗的原生叠层（不拦截鼠标事件）。
final class RightPanelDimView: FlippedNSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = DeskNSInk.window.cgColor
        alphaValue = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(frame rect: NSRect, dimming: CGFloat) {
        let alpha = 0.65 * dimming
        if alpha <= 0.001 || rect.width <= 0.5 {
            isHidden = true
            alphaValue = 0
            return
        }
        isHidden = false
        if frame != rect { frame = rect }
        alphaValue = alpha
    }
}

/// 右侧面板开关(sidebar.right,⌘← / ⌥⌘I),只在面板收着时出现;展开后由面板自己右上角的按钮收起。
struct RightPanelToggleButton: View {
    @ObservedObject var model: RightPanelModel

    var body: some View {
        if model.isCollapsed {
            DeskIconButton(system: "sidebar.right", help: "显示右侧面板 ⌘←", size: 30, glyph: 15) {
                model.isCollapsed = false
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .accessibilityLabel("显示右侧面板")
        }
    }
}
