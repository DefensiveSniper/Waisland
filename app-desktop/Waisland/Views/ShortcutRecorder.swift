import SwiftUI
import AppKit

/// 录制互斥:local monitor 是 **app 级**的,两个 recorder 同时进入录制态会各装一个
/// monitor 互抢按键(一次按键可能被同时绑到两行快捷键)。任何 recorder 开始录制前,
/// 先停掉当前登记的那个;归属用 sessionID 判定,避免误清别家的登记。
@MainActor
enum ActiveShortcutRecorder {
    static var current: (id: UUID, stop: () -> Void)?
}

/// A click-to-record keyboard-shortcut field. Click the chip → it starts listening
/// (pulsing accent border + live modifier preview); press a key combo → it captures
/// and persists it. Click again to cancel. Used for the 快捷键 rows.
struct ShortcutRecorder: View {
    let storageKey: String
    let fallback: KeyCombo
    var onChange: ((KeyCombo) -> Void)?

    @AppStorage private var encoded: String
    @State private var recording = false
    @State private var liveMods: NSEvent.ModifierFlags = []
    @State private var monitor: Any?
    @State private var sessionID = UUID()
    @State private var hovering = false

    init(storageKey: String, fallback: KeyCombo, onChange: ((KeyCombo) -> Void)? = nil) {
        self.storageKey = storageKey
        self.fallback = fallback
        self.onChange = onChange
        _encoded = AppStorage(wrappedValue: "", storageKey)
    }

    private var combo: KeyCombo { KeyCombo.decode(encoded) ?? fallback }

    var body: some View {
        // 录制中描边与芯片一起呼吸:0.65s 一程往返,按时刻算(每秒 30 帧),不录制时停住
        Button(action: toggle) {
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !recording)) { context in
                chip(pulse: recording ? 0.5 - 0.5 * cos(context.date.timeIntervalSinceReferenceDate * .pi / 0.65) : 0)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .waiTooltip(recording ? "按下新的快捷键，或再次点击取消" : "点击以更改快捷键")
        .onDisappear(perform: stop)
        // 窗口失焦即停:录制态的 monitor 会吞掉全 app 的下一次按键(包括岛 composer 的
        // 输入),焦点一旦离开就不该继续等待按键。任意窗口 resignKey 都触发,宁停勿吞。
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if recording { stop() }
        }
    }

    private func chip(pulse: Double) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let ink: Color = recording ? .accentColor : hovering ? .primary : .secondary
        // 可点改绑的芯片才有 hover 加深；固定项用 StaticShortcutChip，恒定静息色。
        let fill: Color = recording ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovering ? 0.14 : 0.07)
        let edge: Color = recording ? Color.accentColor.opacity(0.3 + 0.65 * pulse)
                                    : Color.primary.opacity(hovering ? 0.12 : 0)
        let scale = CGFloat(1 + 0.05 * pulse)
        return Text(recording ? recordingLabel : combo.display)
            .font(.system(size: 12.5, weight: .medium, design: recording ? .default : .monospaced))
            .foregroundStyle(ink)
            .frame(minWidth: 56)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(edge, lineWidth: 1.5))
            .scaleEffect(scale)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: recording)
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var recordingLabel: String {
        var s = ""
        if liveMods.contains(.control) { s += "⌃" }
        if liveMods.contains(.option)  { s += "⌥" }
        if liveMods.contains(.shift)   { s += "⇧" }
        if liveMods.contains(.command) { s += "⌘" }
        return s.isEmpty ? "按下快捷键…" : s + "…"
    }

    private func toggle() { recording ? stop() : start() }

    private func start() {
        ActiveShortcutRecorder.current?.stop()      // 互斥:先停掉别家正在进行的录制
        let id = UUID()
        sessionID = id
        ActiveShortcutRecorder.current = (id, stop)
        recording = true
        liveMods = []
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            if event.type == .flagsChanged {
                liveMods = event.modifierFlags.intersection(KeyCombo.relevantMods)
                return nil
            }
            if let captured = KeyCombo.from(event) {
                encoded = captured.encoded
                onChange?(captured)
            }
            stop()
            return nil   // swallow the keystroke so it doesn't leak into the UI
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        recording = false
        liveMods = []
        if ActiveShortcutRecorder.current?.id == sessionID {
            ActiveShortcutRecorder.current = nil    // 只清自己的登记,不动别家刚登记的
        }
    }
}

/// 固定不可改绑的快捷键展示（长按 ⌥ 听写、⌘+方向键收展面板、⌘1 – ⌘5 会话直达），与录制器静息态同款外观。
struct StaticShortcutChip: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
            .foregroundStyle(Color.secondary)
            .frame(minWidth: 56)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
            )
    }
}
