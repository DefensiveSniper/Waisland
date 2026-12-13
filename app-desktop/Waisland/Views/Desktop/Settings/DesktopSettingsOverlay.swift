import AppKit
import SwiftUI

/// 设置弹窗:在盖满主窗口的子窗口里(`DesktopModalHost`),背后压暗,× / Esc / 点背景关闭。`navigation.settings` 为 nil 时不出现。
struct DesktopSettingsOverlay: View {
    let surface: SurfaceState
    @ObservedObject var navigation: DesktopNavigation

    var body: some View {
        ZStack {
            if let section = navigation.settings {
                ModalBackdrop { navigation.closeSettings() }
                    .transition(.opacity)
                GeometryReader { geo in
                    let card = Self.cardSize(in: geo.size)
                    SettingsView(surface: surface,
                                 selection: Binding(get: { navigation.settings ?? section },
                                                    set: { navigation.settings = $0 }),
                                 onClose: { navigation.closeSettings() })
                        .frame(width: card.width, height: card.height)
                        .shadow(color: .black.opacity(0.55), radius: 40, y: 15)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityLabel("设置")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(SettingsEscapeCatcher { navigation.closeSettings() })
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: navigation.settings != nil)
        .environment(\.settingsRevealSession) {
            navigation.page = .session
            navigation.closeSettings()
        }
    }
}

extension DesktopSettingsOverlay {
    /// 卡片 880×620,窄窗口里四边各留 16pt
    static func cardSize(in container: CGSize) -> CGSize {
        CGSize(width: max(0, min(SettingsView.size.width, container.width - 32)),
               height: max(0, min(SettingsView.size.height, container.height - 32)))
    }
}

extension DesktopNavigation {
    func closeSettings() {
        settings = nil
    }
}

private struct SettingsRevealSessionKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    /// 设置里导入或切到一条会话之后:关掉设置、转到会话区。由承载设置的界面提供。
    var settingsRevealSession: () -> Void {
        get { self[SettingsRevealSessionKey.self] }
        set { self[SettingsRevealSessionKey.self] = newValue }
    }
}

// MARK: - Esc

/// 设置弹窗开着时接管 Esc。只认所在窗口自己的按键:确认 sheet、文件面板、录快捷键时都让给它们。
/// 顺带管输入框的失焦:正在输入时点到输入框以外的地方,输入框交出焦点(AppKit 默认点空白处不失焦)。
struct SettingsEscapeCatcher: NSViewRepresentable {
    let onEscape: () -> Void

    func makeNSView(context: Context) -> SettingsEscapeView {
        let view = SettingsEscapeView()
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ view: SettingsEscapeView, context: Context) {
        view.onEscape = onEscape
    }

    static func dismantleNSView(_ view: SettingsEscapeView, coordinator: ()) {
        view.stop()
    }
}

final class SettingsEscapeView: NSView {
    static let escapeKeyCode: UInt16 = 53

    var onEscape: () -> Void = {}
    private var monitor: Any?
    private var clickMonitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// 本地监听先于输入框拿到按键。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(keyCode: event.keyCode, modifiers: event.modifierFlags,
                               eventWindow: event.window) ? nil : event
        }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.resignIfClickedOutside(event)
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        monitor = nil
        clickMonitor = nil
    }

    /// 点在输入框以外:等这次点击处理完,焦点若还在原来那个输入框里就交出去。
    /// 点到别的输入框时焦点已经换走,不动;点在按钮上照常先失焦,按钮要焦点会自己再要。
    private func resignIfClickedOutside(_ event: NSEvent) {
        guard let host = window, event.window === host, host.attachedSheet == nil,
              let editing = host.firstResponder as? NSText,
              let content = host.contentView else { return }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        var hit = content.hitTest(point)
        while let view = hit {
            if view is NSText || view is NSTextField { return }
            hit = view.superview
        }
        DispatchQueue.main.async {
            if host.firstResponder === editing { host.makeFirstResponder(nil) }
        }
    }

    /// 处理了就返回 true(事件被吞掉)。
    func handle(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, eventWindow: NSWindow?) -> Bool {
        let held = modifiers.intersection([.command, .option, .control, .shift])
        guard keyCode == Self.escapeKeyCode, held.isEmpty,
              ActiveShortcutRecorder.current == nil,
              let host = window, eventWindow === host, host.attachedSheet == nil else { return false }
        // 正在输入时 Esc 先交给输入框(收起展开的密钥、清空搜索、放弃改名),随后输入框交出焦点;
        // 没在输入时 Esc 才关设置
        if host.firstResponder is NSText {
            DispatchQueue.main.async {
                if host.firstResponder is NSText { host.makeFirstResponder(nil) }
            }
            return false
        }
        onEscape()
        return true
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    }
}
