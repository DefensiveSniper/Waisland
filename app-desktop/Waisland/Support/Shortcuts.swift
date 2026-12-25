import AppKit
import Carbon.HIToolbox

/// A user-rebindable keyboard shortcut: a key plus modifier flags. `keyLabel` is
/// the human-readable key captured when recorded (so display works on any layout
/// without re-translating the keycode).
struct KeyCombo: Equatable {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags
    var keyLabel: String

    static let relevantMods: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    /// e.g. "⌥Space", "⌘Q", "Esc", "⌃⇧K"
    var display: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option)  { s += "⌥" }
        if modifiers.contains(.shift)   { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        return s + keyLabel
    }

    /// Carbon modifier mask for `RegisterEventHotKey`.
    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if modifiers.contains(.command) { m |= UInt32(cmdKey) }
        if modifiers.contains(.option)  { m |= UInt32(optionKey) }
        if modifiers.contains(.control) { m |= UInt32(controlKey) }
        if modifiers.contains(.shift)   { m |= UInt32(shiftKey) }
        return m
    }

    func matches(_ event: NSEvent) -> Bool {
        event.keyCode == keyCode &&
        event.modifierFlags.intersection(Self.relevantMods) == modifiers
    }

    // MARK: - Recording / persistence

    /// Build from a recorded key-down event (ignores lone modifier presses).
    static func from(_ event: NSEvent) -> KeyCombo? {
        let mods = event.modifierFlags.intersection(relevantMods)
        let label = specialKeys[event.keyCode]
            ?? event.charactersIgnoringModifiers?.uppercased().nonEmpty
            ?? "Key\(event.keyCode)"
        return KeyCombo(keyCode: event.keyCode, modifiers: mods, keyLabel: label)
    }

    var encoded: String { "\(modifiers.rawValue):\(keyCode):\(keyLabel)" }

    static func decode(_ string: String) -> KeyCombo? {
        let parts = string.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let mr = UInt(parts[0]), let kc = UInt16(parts[1]) else { return nil }
        return KeyCombo(keyCode: kc,
                        modifiers: NSEvent.ModifierFlags(rawValue: mr).intersection(relevantMods),
                        keyLabel: String(parts[2]))
    }

    // MARK: - Defaults

    static let defaultSummon = KeyCombo(keyCode: UInt16(kVK_Space), modifiers: .option, keyLabel: "Space")
    static let defaultCaptureRegion = KeyCombo(keyCode: UInt16(kVK_ANSI_S), modifiers: [.control, .option], keyLabel: "S")
    static let defaultCollapse = KeyCombo(keyCode: UInt16(kVK_Escape), modifiers: [], keyLabel: "Esc")
    static let defaultQuit = KeyCombo(keyCode: UInt16(kVK_ANSI_Q), modifiers: .command, keyLabel: "Q")
    static let defaultNewSession = KeyCombo(keyCode: UInt16(kVK_ANSI_T), modifiers: .command, keyLabel: "T")
    static let defaultCloseSession = KeyCombo(keyCode: UInt16(kVK_ANSI_W), modifiers: .command, keyLabel: "W")

    /// 语音听写绑「长按 ⌥」：单独的修饰键按下不构成 KeyCombo，故固定不可改绑，只作展示。
    static let voiceHoldDisplay = "长按 ⌥"
    static let voiceHoldDuration: TimeInterval = 0.5

    /// 会话直达 ⌘1…⌘5：修饰键固定 ⌘，键位按会话条顺序取第 n 枚 chip，不可改绑。
    static let sessionSwitchModifiers: NSEvent.ModifierFlags = .command
    static let sessionSwitchKeyCodes: [UInt16] = [
        UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_2), UInt16(kVK_ANSI_3),
        UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5),
    ]
    static let sessionSwitchDisplay = "⌘1 – ⌘5"

    /// 主窗口左右面板固定快捷键：⌘↑/⌘↓ 收展左侧面板，⌘←/⌘→ 收展右侧面板。
    enum PanelDirection: Equatable {
        case collapseLeft, expandLeft, expandRight, collapseRight
    }
    static let panelShortcutModifiers: NSEvent.ModifierFlags = .command
    static let leftPanelToggleDisplay = "⌘↑ / ⌘↓"
    static let rightPanelToggleDisplay = "⌘← / ⌘→"

    static let specialKeys: [UInt16: String] = [
        UInt16(kVK_Space): "Space",
        UInt16(kVK_Escape): "Esc",
        UInt16(kVK_Return): "↩",
        UInt16(kVK_Tab): "⇥",
        UInt16(kVK_Delete): "⌫",
        UInt16(kVK_ForwardDelete): "⌦",
        UInt16(kVK_LeftArrow): "←", UInt16(kVK_RightArrow): "→",
        UInt16(kVK_UpArrow): "↑", UInt16(kVK_DownArrow): "↓",
        UInt16(kVK_Home): "↖", UInt16(kVK_End): "↘",
        UInt16(kVK_PageUp): "⇞", UInt16(kVK_PageDown): "⇟",
    ]
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Owns the global summon hotkey and exposes the (live) combos the island's local
/// key monitor checks（收起/退出/会话）。Rebinding a shortcut re-registers the
/// global hotkey; the local ones are read fresh per key event, so no reinstall is needed.
@MainActor
final class ShortcutManager {
    static let shared = ShortcutManager()

    /// Set by the app on launch — invoked when the global summon hotkey fires.
    var onSummon: (() -> Void)?
    var onCaptureRegion: (() -> Void)?

    private var hotkey: GlobalHotkey?
    private var captureHotkey: GlobalHotkey?

    private func combo(_ key: String, _ fallback: KeyCombo) -> KeyCombo {
        guard let raw = UserDefaults.standard.string(forKey: key), let c = KeyCombo.decode(raw) else { return fallback }
        return c
    }

    var summon: KeyCombo { combo(SettingsKeys.shortcutSummon, .defaultSummon) }
    var captureRegion: KeyCombo { combo(SettingsKeys.shortcutCaptureRegion, .defaultCaptureRegion) }
    var collapse: KeyCombo { combo(SettingsKeys.shortcutCollapse, .defaultCollapse) }
    var quit: KeyCombo { combo(SettingsKeys.shortcutQuit, .defaultQuit) }
    var newSession: KeyCombo { combo(SettingsKeys.shortcutNewSession, .defaultNewSession) }
    var closeSession: KeyCombo { combo(SettingsKeys.shortcutCloseSession, .defaultCloseSession) }

    /// ⌘1…⌘5 → 会话条上第 n 枚 chip 的 0 基下标；不是会话直达键则 nil。
    func sessionSwitchIndex(for event: NSEvent) -> Int? {
        guard event.modifierFlags.intersection(KeyCombo.relevantMods) == KeyCombo.sessionSwitchModifiers
        else { return nil }
        return KeyCombo.sessionSwitchKeyCodes.firstIndex(of: event.keyCode)
    }

    /// ⌘+方向键 → 主窗口左右面板收展方向；其余修饰键或按键返回 nil。
    func panelDirection(for event: NSEvent) -> KeyCombo.PanelDirection? {
        panelDirection(keyCode: event.keyCode, modifiers: event.modifierFlags)
    }

    func panelDirection(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> KeyCombo.PanelDirection? {
        guard modifiers.intersection(KeyCombo.relevantMods) == KeyCombo.panelShortcutModifiers
        else { return nil }
        switch keyCode {
        case UInt16(kVK_UpArrow):    return .collapseLeft
        case UInt16(kVK_DownArrow):  return .expandLeft
        case UInt16(kVK_LeftArrow):  return .expandRight
        case UInt16(kVK_RightArrow): return .collapseRight
        default:                     return nil
        }
    }

    /// (Re)register the global summon hotkey from the stored combo.
    func reloadSummon() {
        hotkey = nil   // release old → deinit unregisters it before we grab the combo again
        let combo = summon
        hotkey = GlobalHotkey(keyCode: UInt32(combo.keyCode), modifiers: combo.carbonModifiers, id: 1) { [weak self] in
            self?.onSummon?()
        }
    }

    func reloadCaptureRegion() {
        captureHotkey = nil
        let combo = captureRegion
        captureHotkey = GlobalHotkey(keyCode: UInt32(combo.keyCode), modifiers: combo.carbonModifiers, id: 2) { [weak self] in
            self?.onCaptureRegion?()
        }
    }
}
