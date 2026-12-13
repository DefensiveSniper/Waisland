import AppKit

/// 查看窗的开合编排：窗口复用、从岛放大的黑壳转场、关闭时收回岛。内容与尺寸由子类提供。
@MainActor
class ViewerWindowController: NSObject, NSWindowDelegate {
    private static let transitionDuration: TimeInterval = 0.34
    private let contentSize: NSSize
    private let minimumSize: NSSize
    private let transitionPresenter = TurnViewerTransitionPresenter()
    private var window: NSWindow?
    private var allowsImmediateClose = false

    init(contentSize: NSSize, minimumSize: NSSize) {
        self.contentSize = contentSize
        self.minimumSize = minimumSize
        super.init()
    }

    /// 从展开岛的屏幕区域放大到查看窗终态，同时触发岛自身收缩。
    /// 窗口已存在时调 `refresh` 换内容，否则用 `makeContent` 建窗。
    func show(title: String, refresh: () -> Void, makeContent: () -> NSViewController) {
        let sourceFrame = visibleIslandFrame()
        NotificationCenter.default.post(name: .turnViewerWillShow, object: self)
        NSApp.activate(ignoringOtherApps: true)

        if let window {
            refresh()
            window.title = title
            present(window, from: sourceFrame)
            return
        }

        let window = makeWindow(contentViewController: makeContent())
        window.title = title
        self.window = window
        centerOnActiveScreen(window)
        present(window, from: sourceFrame)
    }

    /// 创建支持缩放和全屏的标准 macOS 窗口，保持正文选择与滚动行为原生可用。
    private func makeWindow(contentViewController: NSViewController) -> NSWindow {
        let window = NSWindow(contentViewController: contentViewController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1)
        window.minSize = minimumSize
        window.setContentSize(contentSize)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.animationBehavior = .none
        window.delegate = self
        return window
    }

    /// 统一拦截系统红色关闭按钮及其它 AppKit 关闭请求，先执行反向转场再允许销毁窗口。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !allowsImmediateClose else { return true }
        close(sender)
        return false
    }

    /// 从当前可见岛读取屏幕坐标；没有岛窗口时返回 nil 并直接显示查看窗终态。
    private func visibleIslandFrame() -> NSRect? {
        NSApp.windows.first { $0 is IslandPanel && $0.isVisible }?.frame
    }

    /// 真实窗口只按终态布局一次；动画交给纯图层外壳，避免 Markdown 与 NSTextView 逐帧重排。
    private func present(_ window: NSWindow, from sourceFrame: NSRect?) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        let targetFrame = window.frame
        let shouldAnimate = sourceFrame != nil
            && !window.styleMask.contains(.fullScreen)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        guard shouldAnimate, let sourceFrame else {
            transitionPresenter.cancel()
            window.alphaValue = 1
            window.setFrame(targetFrame, display: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        window.setFrame(targetFrame, display: true)
        window.alphaValue = 0
        window.orderFront(nil)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        transitionPresenter.present(from: sourceFrame,
                                    to: targetFrame,
                                    fromCornerRadius: min(sourceFrame.height / 2, Layout.maxCornerRadius),
                                    toCornerRadius: 14,
                                    fromOpacity: 0.82,
                                    toOpacity: 1,
                                    duration: Self.transitionDuration) { [weak window] in
            guard let window else { return }
            window.alphaValue = 1
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// 隐藏真实内容，以黑壳收缩到岛的展开态 frame，并与岛自身展开动画同步交接。
    /// 岛不跟着展开时(还有别的查看窗开着，或它本来就收着)没有目标 frame，直接关窗。
    private func close(_ window: NSWindow) {
        let request = TurnViewerIslandExpansionRequest(viewer: ObjectIdentifier(self))
        NotificationCenter.default.post(name: .turnViewerWillClose, object: request)
        guard let targetFrame = request.targetFrame,
              !window.styleMask.contains(.fullScreen),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            transitionPresenter.cancel()
            closeImmediately(window)
            return
        }

        let sourceFrame = window.frame
        window.alphaValue = 0
        transitionPresenter.present(from: sourceFrame,
                                    to: targetFrame,
                                    fromCornerRadius: 14,
                                    toCornerRadius: min(targetFrame.height / 2, Layout.maxCornerRadius),
                                    fromOpacity: 1,
                                    toOpacity: 0.82,
                                    duration: Self.transitionDuration) { [weak self, weak window] in
            guard let self, let window else { return }
            self.closeImmediately(window)
        }
    }

    /// 动画终点短暂放行一次真实 close；若 AppKit 再询问 delegate，也不会递归启动转场。
    private func closeImmediately(_ window: NSWindow) {
        allowsImmediateClose = true
        window.close()
        allowsImmediateClose = false
    }

    /// 把首次打开的窗口放到鼠标所在屏幕中央，兼容多显示器工作区。
    private func centerOnActiveScreen(_ window: NSWindow) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else {
            window.center()
            return
        }
        window.setFrameOrigin(NSPoint(
            x: visibleFrame.midX - window.frame.width / 2,
            y: visibleFrame.midY - window.frame.height / 2
        ))
    }
}
