import AppKit
import Combine
import SwiftUI

/// 设置、新会话弹窗所在的窗口:盖满主窗口的透明子窗口。弹窗和会话区分属两个窗口,
/// 指针形状、键盘、滚轮、点击都由系统按窗口分开,会话区里的视图不用管自己有没有被盖住。
final class DesktopModalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    /// 只接键盘、不当主窗口:主窗口保持激活外观
    override var canBecomeMain: Bool { false }

    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.fullScreenAuxiliary]
        appearance = NSAppearance(named: .darkAqua)
        contentView = content
    }

    /// 子窗口是直角的,按主窗口的圆角裁掉四个角,压暗层才不会压到圆角外面的桌面
    func clip(cornerRadius: CGFloat) {
        guard let view = contentView else { return }
        view.wantsLayer = true
        guard let layer = view.layer, layer.cornerRadius != cornerRadius else { return }
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
    }

    /// 主窗口的圆角半径。系统没有公开读法,读不到时用本机量到的 16pt;全屏时没有圆角。
    static func cornerRadius(of window: NSWindow) -> CGFloat {
        if window.styleMask.contains(.fullScreen) { return 0 }
        let key = "_cornerRadius"
        if window.responds(to: Selector((key))), let value = window.value(forKey: key) as? NSNumber {
            return CGFloat(value.doubleValue)
        }
        return 16
    }
}

/// 跟着 `DesktopNavigation` 里两个弹窗的开关挂上、撤下子窗口。主窗口还没建或不可见时先不挂,`attach` 时补上。
@MainActor
final class DesktopModalHost {
    /// 与弹窗的淡出动画等长,走完再撤窗口
    static let fadeOut: TimeInterval = 0.18

    private let makeContent: () -> NSView
    private(set) var panel: DesktopModalPanel?
    private weak var parent: NSWindow?
    private(set) var isPresenting = false
    private var hideToken = 0
    private var subscriptions: Set<AnyCancellable> = []
    /// 弹窗窗口拿到或交出键盘时调用;主窗口据此算用户是否正看着它
    var onKeyChange: () -> Void = {}

    init<Content: View>(navigation: DesktopNavigation, content: @escaping () -> Content) {
        makeContent = {
            let hosting = NSHostingView(rootView: content())
            hosting.sizingOptions = []
            return hosting
        }
        isPresenting = navigation.isModalOpen
        // 等值赋上再挂窗口,见 `modalDidChange`
        navigation.modalDidChange
            .removeDuplicates()
            .sink { [weak self] open in
                guard let self else { return }
                isPresenting = open
                sync()
            }
            .store(in: &subscriptions)
    }

    var isKey: Bool { panel?.isKeyWindow == true }

    /// 主窗口建好或重新上屏时调用。先把空的子窗口建好,第一次打开弹窗也有淡入。
    func attach(to window: NSWindow) {
        parent = window
        if panel == nil { _ = makePanel() }
        sync()
    }

    /// 按当前开关挂上或撤下;弹窗开着时把键盘交给弹窗。
    func sync() {
        guard isPresenting else { scheduleDetach(); return }
        guard let parent, parent.isVisible else { detach(); return }
        hideToken += 1
        let panel = self.panel ?? makePanel()
        panel.ignoresMouseEvents = false
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            panel.setFrame(parent.frame, display: false)
            parent.addChildWindow(panel, ordered: .above)
        }
        followParentFrame()
        if !panel.isVisible || !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
    }

    /// 子窗口跟着主窗口移动,但不跟着改大小;主窗口改大小、进出全屏时调用,圆角也跟着重算
    func followParentFrame() {
        guard let panel, let parent, panel.parent === parent else { return }
        panel.clip(cornerRadius: DesktopModalPanel.cornerRadius(of: parent))
        guard panel.frame != parent.frame else { return }
        panel.setFrame(parent.frame, display: true)
    }

    /// 立刻撤下(主窗口关掉时);开关不变,主窗口再上屏时 `attach` 会挂回来。
    func detach() {
        guard let panel else { return }
        hideToken += 1
        let wasKey = panel.isKeyWindow
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        if wasKey, let parent, parent.isVisible { parent.makeKey() }
    }

    /// 关弹窗:先放开指针、把键盘还给主窗口,淡出走完再撤窗口;期间又打开就作罢。
    private func scheduleDetach() {
        guard let panel, panel.isVisible else { return }
        panel.ignoresMouseEvents = true
        if panel.isKeyWindow, let parent, parent.isVisible { parent.makeKey() }
        hideToken += 1
        let token = hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fadeOut) { [weak self] in
            guard let self, hideToken == token else { return }
            detach()
        }
    }

    private func makePanel() -> DesktopModalPanel {
        let panel = DesktopModalPanel(content: makeContent())
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.publisher(for: name, object: panel)
                .sink { [weak self] _ in self?.onKeyChange() }
                .store(in: &subscriptions)
        }
        self.panel = panel
        return panel
    }
}
