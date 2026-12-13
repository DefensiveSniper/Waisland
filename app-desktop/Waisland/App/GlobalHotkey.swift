import AppKit
import Carbon.HIToolbox

/// A process-wide hotkey registered via Carbon — works without Accessibility /
/// Input-Monitoring permission, even though the app is a background accessory.
final class GlobalHotkey {
    private var ref: EventHotKeyRef?
    private let id: UInt32
    /// handlers/installed 被 Carbon 派发回调与主线程 init/deinit 同时访问 → 用锁串行化。
    private static let lock = NSLock()
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false

    /// `keyCode` is a virtual key (e.g. `kVK_Space`); `modifiers` are Carbon masks
    /// (e.g. `optionKey`). Returns nil if registration fails.
    init?(keyCode: UInt32, modifiers: UInt32, id: UInt32 = 1, handler: @escaping () -> Void) {
        self.id = id
        GlobalHotkey.lock.lock(); GlobalHotkey.handlers[id] = handler; GlobalHotkey.lock.unlock()
        GlobalHotkey.installDispatcherIfNeeded()
        let hotID = EventHotKeyID(signature: OSType(0x57414921), id: id)   // 'WAI!'
        let status = RegisterEventHotKey(keyCode, modifiers, hotID,
                                         GetEventDispatcherTarget(), 0, &ref)
        if status != noErr {
            GlobalHotkey.lock.lock(); GlobalHotkey.handlers[id] = nil; GlobalHotkey.lock.unlock()
            return nil
        }
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        GlobalHotkey.lock.lock(); GlobalHotkey.handlers[id] = nil; GlobalHotkey.lock.unlock()  // 清理,避免陈旧闭包泄露
    }

    private static func installDispatcherIfNeeded() {
        lock.lock(); let already = installed; installed = true; lock.unlock()
        guard !already else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: OSType(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ -> OSStatus in
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let hid = hkID.id
            DispatchQueue.main.async {
                GlobalHotkey.lock.lock(); let h = GlobalHotkey.handlers[hid]; GlobalHotkey.lock.unlock()
                h?()
            }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
