import AppKit
import SwiftUI

extension NSAttributedString.Key {
    /// 富文本内联路径与标签的自绘悬浮提示,替代系统 `.toolTip`
    static let waiTooltip = NSAttributedString.Key("wai.tooltip")
}

/// 悬浮提示位置计算:默认锚点正下方居中,贴边回收,底部放不下时翻到上方。
enum WaiTooltipLayout {
    static let gap: CGFloat = 6
    static let edgeInset: CGFloat = 8

    static func frame(contentSize: CGSize, anchor: NSRect, visibleScreen: NSRect) -> NSRect {
        let width = contentSize.width
        let height = contentSize.height
        let minX = visibleScreen.minX + edgeInset
        let maxX = max(minX, visibleScreen.maxX - width - edgeInset)
        let x = min(max(anchor.midX - width / 2, minX), maxX)

        var y = anchor.minY - height - gap
        if y < visibleScreen.minY + edgeInset {
            let above = anchor.maxY + gap
            y = min(above, visibleScreen.maxY - height - edgeInset)
        }
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }
}

/// 全应用统一的自绘悬浮提示控制器:复用单扇无边框非激活 NSPanel,支持主窗、灵动岛与设置窗。
@MainActor
final class WaiTooltip {
    static let shared = WaiTooltip()

    static let initialDelay: TimeInterval = 0.38
    static let warmDelay: TimeInterval = 0.08
    static let warmWindow: TimeInterval = 0.28

    typealias AnchorProvider = @MainActor () -> (rect: NSRect, window: NSWindow)?

    private var panel: WaiTooltipPanel?
    private var currentToken: UUID?
    private var currentText = ""
    private var currentAnchor: AnchorProvider?
    private var isVisible = false
    private var lastDismissedAt: Date?
    private var pendingWork: DispatchWorkItem?
    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    private init() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel(token: nil) }
        }
    }

    func schedule(token: UUID, text: String, anchor: @escaping AnchorProvider) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancel(token: token)
            return
        }
        pendingWork?.cancel()
        pendingWork = nil
        currentToken = token
        currentText = trimmed
        currentAnchor = anchor
        installEventMonitorIfNeeded()

        let warm = isVisible || (lastDismissedAt.map { Date().timeIntervalSince($0) <= Self.warmWindow } ?? false)
        let delay = warm ? Self.warmDelay : Self.initialDelay
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.showIfCurrent(token: token) }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func updateText(token: UUID, text: String?) {
        guard currentToken == token else { return }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            cancel(token: token)
            return
        }
        guard trimmed != currentText else { return }
        currentText = trimmed
        if isVisible {
            showIfCurrent(token: token)
        }
    }

    func cancel(token: UUID?) {
        if let token, currentToken != token { return }
        pendingWork?.cancel()
        pendingWork = nil
        currentToken = nil
        currentText = ""
        currentAnchor = nil
        if isVisible {
            isVisible = false
            lastDismissedAt = Date()
            if let panel {
                panel.parent?.removeChildWindow(panel)
                panel.orderOut(nil)
            }
        }
        removeEventMonitor()
    }

    private func showIfCurrent(token: UUID) {
        guard currentToken == token, !currentText.isEmpty, let target = currentAnchor?() else { return }
        guard target.window.isVisible, !target.rect.isEmpty else {
            cancel(token: token)
            return
        }
        // 指针已经移出锚点或被其它浮窗盖住时不弹,避免遗漏 exit 事件导致幽灵气泡
        let pointer = NSEvent.mouseLocation
        guard NSMouseInRect(pointer, target.rect.insetBy(dx: -2, dy: -2), false) else {
            cancel(token: token)
            return
        }
        let topWindow = NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0)
        guard topWindow == target.window.windowNumber else {
            cancel(token: token)
            return
        }
        let panel = self.panel ?? WaiTooltipPanel()
        self.panel = panel
        let wasVisible = isVisible
        isVisible = true
        panel.present(text: currentText, anchor: target.rect, attachedTo: target.window, fade: !wasVisible)
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.cancel(token: nil) }
            return event
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }
}

/// 自绘悬浮提示气泡本体,视觉与 DeskMenu / StepHoverTip 一致。
final class WaiTooltipPanel: NSPanel {
    private let label = NSTextField(wrappingLabelWithString: "")
    private var widthConstraint: NSLayoutConstraint!
    private static let maxWidth: CGFloat = 320
    /// NSTextFieldCell 自带左右各 2pt 内距，约束留 7pt 使视觉左右留白均为 ~9pt。
    private static let horizontalInset: CGFloat = 14
    private static let verticalInset: CGFloat = 10

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 120, height: 26),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        ignoresMouseEvents = true
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let container = NSVisualEffectView()
        container.material = .popover
        container.blendingMode = .behindWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 7
        container.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.72).cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        container.layer?.masksToBounds = true

        label.font = .systemFont(ofSize: 11.5, weight: .regular)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 6
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(label)
        container.translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = container.widthAnchor.constraint(equalToConstant: 120)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.horizontalInset / 2),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.horizontalInset / 2),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: Self.verticalInset / 2),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Self.verticalInset / 2),
            widthConstraint,
        ])
        contentView = container
    }

    func present(text: String, anchor: NSRect, attachedTo parentWindow: NSWindow, fade: Bool) {
        let size = measure(text: text)
        let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetFrame = WaiTooltipLayout.frame(contentSize: size, anchor: anchor, visibleScreen: screenFrame)
        setFrame(targetFrame, display: true)

        if let existingParent = parent, existingParent !== parentWindow {
            existingParent.removeChildWindow(self)
        }
        if parentWindow.childWindows?.contains(self) != true {
            parentWindow.addChildWindow(self, ordered: .above)
        }
        if fade && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            alphaValue = 0
            orderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.11
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
            orderFront(nil)
        }
    }

    /// 供自绘展示与离屏验证共用:按单行自然宽与上限决定最终气泡尺寸。
    func measure(text: String) -> CGSize {
        label.stringValue = text
        let maxTextWidth = Self.maxWidth - Self.horizontalInset
        let natural = label.cell?.cellSize(forBounds: NSRect(
            x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        )).width ?? 0
        let multiLine = text.contains("\n") || natural > maxTextWidth
        label.alignment = multiLine ? .natural : .center
        let textWidth = min(ceil(natural), maxTextWidth)
        label.preferredMaxLayoutWidth = textWidth
        widthConstraint.constant = textWidth + Self.horizontalInset
        contentView?.layoutSubtreeIfNeeded()
        let fitted = contentView?.fittingSize ?? CGSize(width: textWidth + Self.horizontalInset, height: 26)
        return CGSize(width: ceil(widthConstraint.constant), height: max(ceil(fitted.height), 24))
    }
}

// MARK: - SwiftUI 修饰器

private struct WaiTooltipsEnabledKey: EnvironmentKey { static let defaultValue = true }

extension EnvironmentValues {
    /// ImageRenderer 画不了 AppKit 视图(会画成黄底禁止符),截视图成图时关掉提示锚点
    var waiTooltipsEnabled: Bool {
        get { self[WaiTooltipsEnabledKey.self] }
        set { self[WaiTooltipsEnabledKey.self] = newValue }
    }
}

extension View {
    /// 统一自绘悬浮提示,替代系统 `.help`。空字符串或 nil 时不弹。
    func waiTooltip(_ text: String?) -> some View {
        modifier(WaiTooltipModifier(text: text))
    }
}

private struct WaiTooltipModifier: ViewModifier {
    let text: String?
    @Environment(\.waiTooltipsEnabled) private var enabled

    func body(content: Content) -> some View {
        if enabled {
            content.background(WaiTooltipAnchor(text: text))
        } else {
            content
        }
    }
}

private struct WaiTooltipAnchor: NSViewRepresentable {
    let text: String?

    func makeNSView(context: Context) -> WaiTooltipAnchorView {
        let view = WaiTooltipAnchorView()
        view.text = text
        return view
    }

    func updateNSView(_ view: WaiTooltipAnchorView, context: Context) {
        view.update(text: text)
    }

    static func dismantleNSView(_ view: WaiTooltipAnchorView, coordinator: ()) {
        view.teardown()
    }
}

final class WaiTooltipAnchorView: NSView {
    let token = UUID()
    var text: String?
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // macOS 14+ 默认 clipsToBounds=false,必须开启否则 .inVisibleRect 跟踪区会扩到整窗
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(text: String?) {
        let hadText = !(self.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.text = text
        if hadText != hasText { updateTrackingAreas() }
        WaiTooltip.shared.updateText(token: token, text: text)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        WaiTooltip.shared.schedule(token: token, text: text) { [weak self] in
            guard let self else { return nil }
            return Self.screenAnchor(for: self)
        }
    }

    /// macOS 14+ 默认 `clipsToBounds == false`,`visibleRect` 会扩成整窗大小;必须先与 `bounds` 求交
    static func screenAnchor(for view: NSView) -> (rect: NSRect, window: NSWindow)? {
        guard let window = view.window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        let visible = view.bounds.intersection(view.visibleRect)
        guard !visible.isEmpty else { return nil }
        return (window.convertToScreen(view.convert(visible, to: nil)), window)
    }

    override func mouseExited(with event: NSEvent) {
        WaiTooltip.shared.cancel(token: token)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { WaiTooltip.shared.cancel(token: token) }
    }

    func teardown() {
        WaiTooltip.shared.cancel(token: token)
    }

    deinit {
        let token = self.token
        Task { @MainActor in WaiTooltip.shared.cancel(token: token) }
    }
}

// MARK: - NSTextView 富文本内联悬浮提示

/// 扫描 NSTextView 里的 `.waiTooltip` 属性区间,按区间挂跟踪区驱动 `WaiTooltip`。
/// 走 tracking area 而非 mouseMoved,在非激活灵动岛面板里也能可靠触发。
@MainActor
final class RichTextTooltipOverlay {
    private struct Entry {
        let range: NSRange
        let text: String
        var frame: NSRect = .zero
    }

    private weak var textView: NSTextView?
    private var entries: [Entry] = []
    private var trackingAreas: [NSTrackingArea] = []
    private let token = UUID()
    private static let trackingIndexKey = "RichTextTooltipOverlay.index"

    init(textView: NSTextView) {
        self.textView = textView
    }

    func reload(from attributedString: NSAttributedString, enabled: Bool = true) {
        dismiss()
        removeTrackingAreas()
        entries.removeAll(keepingCapacity: true)
        guard enabled, attributedString.length > 0 else { return }
        let full = NSRange(location: 0, length: attributedString.length)
        attributedString.enumerateAttribute(.waiTooltip, in: full) { value, range, _ in
            guard let text = value as? String, !text.isEmpty else { return }
            if let last = entries.last, last.text == text, NSMaxRange(last.range) == range.location {
                let merged = NSRange(location: last.range.location, length: last.range.length + range.length)
                entries[entries.count - 1] = Entry(range: merged, text: text)
            } else {
                entries.append(Entry(range: range, text: text))
            }
        }
        layout()
    }

    func layout() {
        guard let textView,
              let layoutManager = textView.layoutManager,
              let container = textView.textContainer, !entries.isEmpty else {
            if entries.isEmpty { removeTrackingAreas() }
            return
        }
        let length = textView.textStorage?.length ?? 0
        guard length > 0 else {
            entries.removeAll(keepingCapacity: true)
            removeTrackingAreas()
            return
        }
        layoutManager.ensureLayout(for: container)
        let origin = textView.textContainerOrigin
        var changed = trackingAreas.count != entries.count
        for index in entries.indices {
            let range = entries[index].range
            guard NSMaxRange(range) <= length else {
                changed = changed || entries[index].frame != .zero
                entries[index].frame = .zero
                continue
            }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += origin.x
            rect.origin.y += origin.y
            if let markdown = layoutManager as? MarkdownLayoutManager {
                rect = markdown.displayedRect(rect, forCharacterAt: range.location, origin: origin)
            }
            changed = changed || entries[index].frame != rect
            entries[index].frame = rect
        }
        if changed { rebuildTrackingAreas() }
    }

    func handleMouseEntered(_ event: NSEvent) {
        guard let index = trackingIndex(from: event), entries.indices.contains(index) else { return }
        let entry = entries[index]
        WaiTooltip.shared.schedule(token: token, text: entry.text) { [weak self] in
            guard let self, let textView = self.textView, let window = textView.window,
                  self.entries.indices.contains(index) else { return nil }
            let rect = self.entries[index].frame.intersection(textView.bounds).intersection(textView.visibleRect)
            guard !rect.isEmpty else { return nil }
            return (window.convertToScreen(textView.convert(rect, to: nil)), window)
        }
    }

    func handleMouseExited(_ event: NSEvent) {
        guard trackingIndex(from: event) != nil else { return }
        dismiss()
    }

    func dismiss() {
        WaiTooltip.shared.cancel(token: token)
    }

    private func rebuildTrackingAreas() {
        guard let textView else { return }
        removeTrackingAreas()
        for (index, entry) in entries.enumerated() where !entry.frame.isEmpty {
            let area = NSTrackingArea(
                rect: entry.frame,
                options: [.mouseEnteredAndExited, .activeAlways],
                owner: textView,
                userInfo: [Self.trackingIndexKey: index]
            )
            textView.addTrackingArea(area)
            trackingAreas.append(area)
        }
    }

    private func removeTrackingAreas() {
        guard let textView else {
            trackingAreas.removeAll()
            return
        }
        for area in trackingAreas { textView.removeTrackingArea(area) }
        trackingAreas.removeAll(keepingCapacity: true)
    }

    private func trackingIndex(from event: NSEvent) -> Int? {
        event.trackingArea?.userInfo?[Self.trackingIndexKey] as? Int
    }
}
