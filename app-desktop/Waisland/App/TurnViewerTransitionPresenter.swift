import AppKit

/// 使用单个显式 Core Animation 图层呈现双向黑壳转场，真实 SwiftUI 窗口不参与逐帧缩放。
@MainActor
final class TurnViewerTransitionPresenter {
    private var panel: NSPanel?
    private var completionTask: DispatchWorkItem?
    private var animationSerial: UInt64 = 0

    /// 在覆盖全部显示器的透明面板中，显式动画黑壳的尺寸、位置、圆角与透明度。
    func present(from sourceFrame: NSRect,
                 to targetFrame: NSRect,
                 fromCornerRadius: CGFloat,
                 toCornerRadius: CGFloat,
                 fromOpacity: Float,
                 toOpacity: Float,
                 duration: TimeInterval,
                 completion: @escaping () -> Void) {
        cancel()
        let desktopFrame = virtualDesktopFrame()
        let source = localFrame(sourceFrame, in: desktopFrame)
        let target = localFrame(targetFrame, in: desktopFrame)
        let panel = makePanel(frame: desktopFrame)
        let rootView = makeRootView(size: desktopFrame.size)
        let shell = makeShellLayer(frame: source,
                                   cornerRadius: fromCornerRadius,
                                   opacity: fromOpacity)
        rootView.layer?.addSublayer(shell)
        panel.contentView = rootView
        self.panel = panel

        animationSerial &+= 1
        let serial = animationSerial
        panel.orderFrontRegardless()

        let animation = makeAnimation(from: source,
                                      to: target,
                                      fromCornerRadius: fromCornerRadius,
                                      toCornerRadius: toCornerRadius,
                                      fromOpacity: fromOpacity,
                                      toOpacity: toOpacity,
                                      duration: duration)
        apply(target, cornerRadius: toCornerRadius, opacity: toOpacity, to: shell)
        shell.add(animation, forKey: "turn-viewer-shell")

        let task = DispatchWorkItem { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel,
                      self.animationSerial == serial else { return }
                panel.orderOut(nil)
                self.panel = nil
                self.completionTask = nil
                completion()
            }
        }
        completionTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: task)
    }

    /// 终止旧转场并移除覆盖面板，旧延迟完成任务同时失效。
    func cancel() {
        animationSerial &+= 1
        completionTask?.cancel()
        completionTask = nil
        panel?.contentView?.layer?.sublayers?.forEach { $0.removeAllAnimations() }
        panel?.orderOut(nil)
        panel = nil
    }

    /// 创建横跨所有显示器的透明非交互面板，跨屏时也只合成一个轻量表面。
    private func makePanel(frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        return panel
    }

    /// 创建只承载 Core Animation 图层的根视图，不挂载 SwiftUI 或文本系统。
    private func makeRootView(size: NSSize) -> NSView {
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer = CALayer()
        view.layer?.backgroundColor = NSColor.clear.cgColor
        return view
    }

    /// 创建与查看窗口同色的纯黑圆角外壳；不加动态阴影，避免缩放期间额外离屏渲染。
    private func makeShellLayer(frame: NSRect,
                                cornerRadius: CGFloat,
                                opacity: Float) -> CALayer {
        let shell = CALayer()
        shell.backgroundColor = NSColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1).cgColor
        let store = ThemeStore.shared
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 仅在非默认主题且允许动效时为黑壳加暖金细边，零额外离屏渲染。
        if !reduced, !store.active.isDefault,
           let spec = store.active.slot(.islandTransitionShell),
           store.isOrnamentActive(for: spec.requiredLevel) {
            let rimColor = spec.colors?.first.flatMap(ThemeColor.init(hex:)) ?? store.active.tokens.islandRimStart
            shell.borderColor = rimColor.withAlpha(spec.opacity ?? 0.50).cgColor
            shell.borderWidth = CGFloat(spec.lineWidth ?? 1.0)
        } else {
            shell.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
            shell.borderWidth = 0.5
        }
        apply(frame, cornerRadius: cornerRadius, opacity: opacity, to: shell)
        return shell
    }

    /// 构造显式动画组；不依赖 AppKit 默认 action，确保 layer-hosting 视图中也稳定播放。
    private func makeAnimation(from source: NSRect,
                               to target: NSRect,
                               fromCornerRadius: CGFloat,
                               toCornerRadius: CGFloat,
                               fromOpacity: Float,
                               toOpacity: Float,
                               duration: TimeInterval) -> CAAnimationGroup {
        let bounds = CABasicAnimation(keyPath: "bounds")
        bounds.fromValue = NSValue(rect: NSRect(origin: .zero, size: source.size))
        bounds.toValue = NSValue(rect: NSRect(origin: .zero, size: target.size))

        let position = CABasicAnimation(keyPath: "position")
        position.fromValue = NSValue(point: NSPoint(x: source.midX, y: source.midY))
        position.toValue = NSValue(point: NSPoint(x: target.midX, y: target.midY))

        let corner = CABasicAnimation(keyPath: "cornerRadius")
        corner.fromValue = fromCornerRadius
        corner.toValue = toCornerRadius

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = fromOpacity
        opacity.toValue = toOpacity

        let group = CAAnimationGroup()
        group.animations = [bounds, position, corner, opacity]
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        return group
    }

    /// 同步写入动画终态模型值，显式动画负责展示从起点到终点的插值过程。
    private func apply(_ frame: NSRect,
                       cornerRadius: CGFloat,
                       opacity: Float,
                       to layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.bounds = CGRect(origin: .zero, size: frame.size)
        layer.position = CGPoint(x: frame.midX, y: frame.midY)
        layer.cornerRadius = cornerRadius
        layer.opacity = opacity
        CATransaction.commit()
    }

    /// 把全局屏幕坐标转换为覆盖面板内部坐标。
    private func localFrame(_ frame: NSRect, in desktopFrame: NSRect) -> NSRect {
        frame.offsetBy(dx: -desktopFrame.minX, dy: -desktopFrame.minY)
    }

    /// 返回所有显示器 frame 的并集；无可用屏幕时退回主屏或零矩形。
    private func virtualDesktopFrame() -> NSRect {
        NSScreen.screens.map(\.frame).reduce(nil as NSRect?) { partial, frame in
            partial.map { $0.union(frame) } ?? frame
        } ?? NSScreen.main?.frame ?? .zero
    }
}
