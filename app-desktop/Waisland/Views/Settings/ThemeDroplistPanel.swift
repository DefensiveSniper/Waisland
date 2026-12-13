import AppKit
import Combine
import SwiftUI

/// 主题下拉浮层与离屏快照共享的布局度量，保证命中测试与渲染坐标一致。
enum ThemeDroplistMetrics {
    static let width: CGFloat = 232
    static let maxHeight: CGFloat = 340
    static let outerPadding: CGFloat = 6
    static let headerHeight: CGFloat = 24
    static let headerGap: CGFloat = 4
    static let rowHeight: CGFloat = 40
    static let rowGap: CGFloat = 2
    static let anchorGap: CGFloat = 14
    static let anchorBottomOffset: CGFloat = 6

    static var listTop: CGFloat {
        outerPadding + headerHeight + headerGap
    }

    static var chromeHeight: CGFloat {
        outerPadding * 2 + headerHeight + headerGap
    }

    static var maxListHeight: CGFloat {
        maxHeight - chromeHeight
    }

    static func listContentHeight(themeCount: Int) -> CGFloat {
        guard themeCount > 0 else { return 0 }
        return CGFloat(themeCount) * rowHeight + CGFloat(themeCount - 1) * rowGap
    }

    static func visibleListHeight(themeCount: Int) -> CGFloat {
        min(listContentHeight(themeCount: themeCount), maxListHeight)
    }

    static func panelSize(themeCount: Int) -> CGSize {
        CGSize(width: width, height: chromeHeight + visibleListHeight(themeCount: themeCount))
    }

    static func maxScroll(themeCount: Int) -> CGFloat {
        max(0, listContentHeight(themeCount: themeCount) - visibleListHeight(themeCount: themeCount))
    }

    static func rowSpan(at index: Int) -> (top: CGFloat, bottom: CGFloat) {
        let top = CGFloat(index) * (rowHeight + rowGap)
        return (top, top + rowHeight)
    }

    static func hitThemeID(at point: CGPoint, themes: [ThemeSummary], scroll: CGFloat) -> String? {
        guard point.x >= outerPadding, point.x <= width - outerPadding else { return nil }
        let visible = visibleListHeight(themeCount: themes.count)
        guard point.y >= listTop, point.y < listTop + visible else { return nil }
        let contentY = point.y - listTop + scroll
        for (index, item) in themes.enumerated() {
            let span = rowSpan(at: index)
            if contentY >= span.top, contentY < span.bottom {
                return item.id
            }
        }
        return nil
    }
}

@MainActor
final class ThemeDroplistState: ObservableObject {
    static let snapshot = ThemeDroplistState()

    @Published var highlightedID: String?
    @Published var scroll: CGFloat = 0
}

/// 非激活主题下拉面板：不抢设置窗口焦点，由顶层 AppKit 透明视图接管悬停与首次点击。
private final class ThemeDroplistPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 管理「设置 → 关于」图标右侧的主题选择浮层生命周期、摆放、键盘与外部点击收起。
@MainActor
final class ThemeDroplistController: ObservableObject {
    static let shared = ThemeDroplistController()

    @Published private(set) var isOpen = false

    private static let openDuration: TimeInterval = 0.11
    private static let scrollToClose: CGFloat = 8

    private var panel: ThemeDroplistPanel?
    private var state = ThemeDroplistState()
    private weak var anchorView: NSView?
    private weak var hostWindow: NSWindow?
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []
    private var themesCancellable: AnyCancellable?
    private var outsideScroll: CGFloat = 0

    private init() {}

    func toggle(from anchor: NSView) {
        if isOpen {
            dismiss()
        } else {
            present(from: anchor)
        }
    }

    func present(from anchor: NSView) {
        dismiss()
        guard let host = anchor.window else { return }

        let store = ThemeStore.shared
        let state = ThemeDroplistState()
        self.state = state
        self.anchorView = anchor
        self.hostWindow = host
        self.outsideScroll = 0

        let size = ThemeDroplistMetrics.panelSize(themeCount: store.available.count)
        let target = Self.panelFrame(for: anchor, in: host, size: size)

        let panel = ThemeDroplistPanel(
            contentRect: target,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = NSWindow.Level(rawValue: max(host.level.rawValue + 1, NSWindow.Level.popUpMenu.rawValue))
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: ThemeDroplistContent(
            store: store,
            state: state,
            castsShadow: false
        ))
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]

        let input = ThemeDroplistInput(frame: container.bounds)
        input.autoresizingMask = [.width, .height]
        input.controller = self

        container.addSubview(hosting)
        container.addSubview(input)
        panel.contentView = container
        self.panel = panel
        self.isOpen = true

        // 轻微右移淡入，打开后刷新阴影贴合圆角轮廓。
        var start = target
        start.origin.x -= 4
        panel.setFrame(start, display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.openDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
        DispatchQueue.main.async { [weak panel] in panel?.invalidateShadow() }

        observe(host: host)
    }

    func dismiss() {
        let hadPanel = panel != nil || isOpen
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        themesCancellable?.cancel()
        themesCancellable = nil
        panel?.orderOut(nil)
        panel = nil
        anchorView = nil
        hostWindow = nil
        outsideScroll = 0
        if hadPanel { isOpen = false }
    }

    /// 优先贴在 92×92 图标右侧且底边高于标题区，右侧放不下时翻到左侧并限位在屏内。
    static func panelFrame(for anchor: NSView, in host: NSWindow, size: CGSize) -> NSRect {
        let rectInWindow = anchor.convert(anchor.bounds, to: nil)
        let anchorRect = host.convertToScreen(rectInWindow)
        let screen = host.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: 8, dy: 8)

        let rightX = anchorRect.maxX + ThemeDroplistMetrics.anchorGap
        let leftX = anchorRect.minX - ThemeDroplistMetrics.anchorGap - size.width
        let x: CGFloat
        if rightX + size.width <= visible.maxX {
            x = rightX
        } else if leftX >= visible.minX {
            x = leftX
        } else {
            x = min(max(rightX, visible.minX), visible.maxX - size.width)
        }

        let preferredY: CGFloat
        if size.height <= anchorRect.height {
            preferredY = anchorRect.midY - size.height / 2
        } else {
            preferredY = anchorRect.minY - ThemeDroplistMetrics.anchorBottomOffset
        }
        let y = min(max(preferredY, visible.minY), visible.maxY - size.height)
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func observe(host: NSWindow) {
        if let local = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown],
            handler: { [weak self] event in
                guard let self, event.window !== self.panel else { return event }
                // 点在锚点图标上时吞掉事件，避免收起后立即再次展开。
                let onAnchor = self.isEventOnAnchor(event)
                self.dismiss()
                return onAnchor ? nil : event
            }
        ) { monitors.append(local) }

        if let scroll = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            guard let self, event.window !== self.panel else { return event }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            self.outsideScroll += (abs(event.scrollingDeltaX) + abs(event.scrollingDeltaY)) * scale
            if self.outsideScroll > Self.scrollToClose { self.dismiss() }
            return event
        }) { monitors.append(scroll) }

        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self else { return event }
            return self.handleKey(event.keyCode) ? nil : event
        }) { monitors.append(keys) }

        if let global = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown],
            handler: { [weak self] _ in
                self?.dismiss()
            }
        ) { monitors.append(global) }

        let center = NotificationCenter.default
        let onClose: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main,
            using: onClose
        ))
        for name in [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.willCloseNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: host, queue: .main, using: onClose))
        }

        // 热重载增删主题包时同步调整浮层高度与滚动上限。
        themesCancellable = ThemeStore.shared.$available
            .dropFirst()
            .sink { [weak self] themes in
                guard let self, let panel = self.panel,
                      let anchor = self.anchorView, let host = self.hostWindow else { return }
                let nextSize = ThemeDroplistMetrics.panelSize(themeCount: themes.count)
                let nextFrame = Self.panelFrame(for: anchor, in: host, size: nextSize)
                let maxScroll = ThemeDroplistMetrics.maxScroll(themeCount: themes.count)
                if self.state.scroll > maxScroll { self.state.scroll = maxScroll }
                panel.setFrame(nextFrame, display: true)
                panel.invalidateShadow()
            }
    }

    private func isEventOnAnchor(_ event: NSEvent) -> Bool {
        guard let anchor = anchorView, let win = anchor.window, event.window === win else { return false }
        let pt = anchor.convert(event.locationInWindow, from: nil)
        return anchor.bounds.contains(pt)
    }

    private func handleKey(_ code: UInt16) -> Bool {
        let themes = ThemeStore.shared.available
        switch code {
        case 53: // Esc
            dismiss()
            return true
        case 125: // ↓
            stepHighlight(delta: 1, themes: themes)
            return true
        case 126: // ↑
            stepHighlight(delta: -1, themes: themes)
            return true
        case 36, 76: // Return / Enter
            if let id = state.highlightedID {
                ThemeStore.shared.select(id)
            }
            dismiss()
            return true
        default:
            return false
        }
    }

    private func stepHighlight(delta: Int, themes: [ThemeSummary]) {
        guard !themes.isEmpty else { return }
        let anchorID = state.highlightedID ?? ThemeStore.shared.active.id
        let nextIndex: Int
        if let idx = themes.firstIndex(where: { $0.id == anchorID }) {
            nextIndex = (idx + delta + themes.count) % themes.count
        } else {
            nextIndex = delta > 0 ? 0 : themes.count - 1
        }
        state.highlightedID = themes[nextIndex].id
        scrollIntoView(index: nextIndex, themeCount: themes.count)
    }

    private func scrollIntoView(index: Int, themeCount: Int) {
        let span = ThemeDroplistMetrics.rowSpan(at: index)
        let visible = ThemeDroplistMetrics.visibleListHeight(themeCount: themeCount)
        let maxScroll = ThemeDroplistMetrics.maxScroll(themeCount: themeCount)
        if span.top < state.scroll {
            state.scroll = max(0, span.top)
        } else if span.bottom > state.scroll + visible {
            state.scroll = min(maxScroll, span.bottom - visible)
        }
    }

    // MARK: 指针事件（由 ThemeDroplistInput 转发）

    fileprivate func pointerMoved(to point: CGPoint?) {
        guard let point else {
            if state.highlightedID != nil { state.highlightedID = nil }
            return
        }
        let themes = ThemeStore.shared.available
        let nextTheme = ThemeDroplistMetrics.hitThemeID(at: point, themes: themes, scroll: state.scroll)
        if state.highlightedID != nextTheme { state.highlightedID = nextTheme }
    }

    fileprivate func pointerReleased(at point: CGPoint) {
        let themes = ThemeStore.shared.available
        if let id = ThemeDroplistMetrics.hitThemeID(at: point, themes: themes, scroll: state.scroll) {
            ThemeStore.shared.select(id)
            dismiss()
        }
    }

    fileprivate func scrolled(_ event: NSEvent, at point: CGPoint) {
        let count = ThemeStore.shared.available.count
        let maxScroll = ThemeDroplistMetrics.maxScroll(themeCount: count)
        guard maxScroll > 0 else { return }
        let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        let next = min(max(state.scroll - step, 0), maxScroll)
        if next != state.scroll {
            state.scroll = next
            pointerMoved(to: point)
        }
    }
}

/// 盖在浮层内容之上的透明输入层，绕过非激活面板里 SwiftUI 悬停与首次点击丢失的问题。
private final class ThemeDroplistInput: NSView {
    weak var controller: ThemeDroplistController?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        controller?.pointerMoved(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        controller?.pointerMoved(to: bounds.contains(pt) ? pt : nil)
    }

    override func mouseExited(with event: NSEvent) {
        controller?.pointerMoved(to: nil)
    }

    override func mouseDown(with event: NSEvent) {
        controller?.pointerMoved(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            controller?.pointerReleased(at: pt)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        controller?.scrolled(event, at: convert(event.locationInWindow, from: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }
}

/// 主题下拉纯绘制视图：实机浮层面板与离屏快照内联态共用同一份布局。
struct ThemeDroplistContent: View {
    @ObservedObject var store: ThemeStore
    @ObservedObject var state: ThemeDroplistState
    var castsShadow: Bool = false

    private static let fallbackSwatches: [Color] = [
        Color(white: 0.28),
        Color(white: 0.48),
        Color(white: 0.68),
    ]

    var body: some View {
        let themes = store.available
        let listContent = ThemeDroplistMetrics.listContentHeight(themeCount: themes.count)
        let visibleList = ThemeDroplistMetrics.visibleListHeight(themeCount: themes.count)
        let size = ThemeDroplistMetrics.panelSize(themeCount: themes.count)

        VStack(alignment: .leading, spacing: 0) {
            header
            Spacer().frame(height: ThemeDroplistMetrics.headerGap)

            VStack(spacing: ThemeDroplistMetrics.rowGap) {
                ForEach(themes) { item in
                    ThemeDroplistRow(
                        item: item,
                        icon: store.aboutIconImage(for: item.id),
                        isSelected: item.id == store.active.id,
                        isHighlighted: item.id == state.highlightedID,
                        fallbackSwatches: Self.fallbackSwatches
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .frame(height: listContent, alignment: .top)
            .offset(y: -state.scroll)
            .frame(height: visibleList, alignment: .top)
            .clipped()
            .overlay(alignment: .topTrailing) {
                if listContent > visibleList {
                    scrollThumb(content: listContent, visible: visibleList)
                }
            }
        }
        .padding(ThemeDroplistMetrics.outerPadding)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DeskMenuInk.background))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(castsShadow ? 0.45 : 0), radius: 16, y: 8)
    }

    private var header: some View {
        Text("外观主题")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.white.opacity(0.56))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: ThemeDroplistMetrics.headerHeight)
    }

    private func scrollThumb(content: CGFloat, visible: CGFloat) -> some View {
        let track = max(visible - 6, 1)
        let thumb = max(22, track * visible / content)
        let progress = state.scroll / max(content - visible, 1)
        return Capsule()
            .fill(Color.white.opacity(0.26))
            .frame(width: 3, height: thumb)
            .padding(.trailing, 1)
            .offset(y: 3 + (track - thumb) * progress)
    }
}

private struct ThemeDroplistRow: View {
    let item: ThemeSummary
    let icon: NSImage?
    let isSelected: Bool
    let isHighlighted: Bool
    let fallbackSwatches: [Color]

    private var swatchColors: [Color] {
        let resolved = item.swatches.prefix(3).map(\.swiftUIColor)
        return resolved.isEmpty ? fallbackSwatches : resolved
    }

    var body: some View {
        HStack(spacing: 9) {
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(Color.white.opacity(isHighlighted || isSelected ? 0.96 : 0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    ForEach(Array(swatchColors.enumerated()), id: \.offset) { _, color in
                        Circle()
                            .fill(color)
                            .frame(width: 5, height: 5)
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                    }
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "checkmark")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(isSelected ? 0.92 : 0))
                .frame(width: 16, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(height: ThemeDroplistMetrics.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(isHighlighted ? 0.11 : isSelected ? 0.05 : 0))
        )
    }
}
