import AppKit

/// A borderless, transparent floating panel that can still become key,
/// so the text field inside accepts keyboard input (Spotlight-style).
final class IslandPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false                // no shadow in any state — flat, merges with the notch
        isFloatingPanel = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        level = .statusBar               // sits above normal windows, just under the menu bar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none        // we drive size/position animations ourselves
    }

    // Borderless windows refuse key status by default — opt back in so typing works.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 点在会话正文之外(空白、按钮、别的消息)时收起当前正文选区。每条回复各是一个
    /// NSTextView,点空白处没有任何视图接手焦点,系统也就不会清选区 —— 用户会觉得
    /// 「选中后怎么点都取消不掉」。点到另一个文本视图时由它接手焦点,失焦处理会清。
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           let selecting = firstResponder as? SelectableMarkdownTextView,
           selecting.selectedRange().length > 0,
           let content = contentView {
            let point = content.superview?.convert(event.locationInWindow, from: nil)
                ?? event.locationInWindow
            let hit = content.hitTest(point)
            if hit == nil || !(hit!.isDescendant(of: selecting)) {
                selecting.collapseSelection()
            }
        }
        super.sendEvent(event)
    }
}
