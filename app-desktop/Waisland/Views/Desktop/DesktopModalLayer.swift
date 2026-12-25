import AppKit
import SwiftUI

/// 主窗口共用的弹窗层，确认框始终在最上方。
struct DesktopModalLayer: View {
    let surface: SurfaceState
    let navigation: DesktopNavigation

    var body: some View {
        ZStack {
            DesktopSettingsOverlay(surface: surface, navigation: navigation)
            DesktopStepDetailOverlay(navigation: navigation)
            DesktopImageOverlay(navigation: navigation)
            DesktopConfirmOverlay(navigation: navigation)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }
}

/// 弹窗背后的压暗层:点一下关掉弹窗;顶上标题栏那一条照旧能拖动主窗口。
struct ModalBackdrop: View {
    let onTap: () -> Void

    var body: some View {
        Color.black.opacity(0.42)   // 与恢复会话弹窗(`SessionRestoreModal`)同一深浅
            .overlay(ModalBackdropArea(onTap: onTap))
    }
}

private struct ModalBackdropArea: NSViewRepresentable {
    let onTap: () -> Void

    func makeNSView(context: Context) -> ModalBackdropView {
        let view = ModalBackdropView()
        view.onTap = onTap
        return view
    }

    func updateNSView(_ view: ModalBackdropView, context: Context) {
        view.onTap = onTap
    }
}

final class ModalBackdropView: NSView {
    var onTap: () -> Void = {}
    private var pressed = false

    override func mouseDown(with event: NSEvent) {
        if let parent = window?.parent, Self.isInTitleBar(event.locationInWindow, of: parent) {
            parent.performDrag(with: event)
            return
        }
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if pressed, bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }

    /// 子窗口与主窗口同大,窗口坐标里高过主窗口内容区顶边的就是标题栏;全屏隐藏标题栏时没有这一条
    static func isInTitleBar(_ point: NSPoint, of parent: NSWindow) -> Bool {
        point.y >= parent.contentLayoutRect.maxY
    }
}
