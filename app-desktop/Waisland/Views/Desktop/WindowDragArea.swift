import AppKit
import SwiftUI

/// 顶栏空白处按住能拖窗口:透明标题栏只盖住窗口最上面一截,往下的部分靠它补上。
/// 双击按系统「双击窗口标题栏」的设置缩放或最小化。
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                WindowDragArea.titlebarDoubleClick(window)
            } else {
                window.performDrag(with: event)
            }
        }
    }

    static func titlebarDoubleClick(_ window: NSWindow) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}

extension View {
    /// 顶栏用:空白处可拖窗口,按钮等控件照常点。纯文字要配 `.allowsHitTesting(false)` 才让得出来。
    func windowDraggable() -> some View {
        background(WindowDragArea())
    }
}
