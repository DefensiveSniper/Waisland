// CU 动作矩阵靶子:每个控件把自己真实收到的输入逐条落盘(JSONL),
// 作为「动作确实抵达 app」的地面真值,与工具自述的结果分开核对。
import AppKit

let logPath = ProcessInfo.processInfo.environment["WAI_MATRIX_LOG"] ?? "/dev/null"
let logHandle: FileHandle? = {
    FileManager.default.createFile(atPath: logPath, contents: nil)
    return FileHandle(forWritingAtPath: logPath)
}()

func record(_ ev: String, _ fields: [String: Any] = [:]) {
    var obj = fields
    obj["ev"] = ev
    obj["t"] = Int(Date().timeIntervalSince1970 * 1000)
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
    logHandle?.write(data)
    logHandle?.write("\n".data(using: .utf8)!)
}

func modifierNames(_ flags: NSEvent.ModifierFlags) -> [String] {
    var out: [String] = []
    if flags.contains(.command) { out.append("cmd") }
    if flags.contains(.shift) { out.append("shift") }
    if flags.contains(.option) { out.append("alt") }
    if flags.contains(.control) { out.append("ctrl") }
    return out
}

/// 不暴露 AXPress 的自绘区域:点击只能靠合成鼠标事件抵达,键盘事件靠第一响应者抵达。
final class PadView: NSView {
    private var tracking: NSTrackingArea?
    private var dragFrom: NSPoint?
    private var downAt = Date()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "pad" }
    override func accessibilityIdentifier() -> String { "mx.pad" }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.88, alpha: 1).setFill()
        bounds.fill()
    }

    override func updateTrackingAreas() {
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
        super.updateTrackingAreas()
    }

    private func mouse(_ name: String, _ e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        record(name, ["clicks": e.clickCount, "mods": modifierNames(e.modifierFlags),
                      "x": Int(p.x), "y": Int(p.y), "inside": bounds.contains(p)])
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        dragFrom = convert(e.locationInWindow, from: nil)
        downAt = Date()
        mouse("pad.leftDown", e)
    }
    override func mouseUp(with e: NSEvent) {
        record("pad.leftUp", ["held_ms": Int(Date().timeIntervalSince(downAt) * 1000)])
    }
    override func rightMouseDown(with e: NSEvent) { mouse("pad.rightDown", e) }
    override func otherMouseDown(with e: NSEvent) { mouse("pad.otherDown", e) }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let from = dragFrom ?? p
        record("pad.dragged", ["dx": Int(p.x - from.x), "dy": Int(p.y - from.y),
                               "mods": modifierNames(e.modifierFlags)])
    }
    override func mouseEntered(with e: NSEvent) { record("pad.entered") }
    override func mouseMoved(with e: NSEvent) { record("pad.moved") }
    override func scrollWheel(with e: NSEvent) {
        record("pad.scrollWheel", ["dy": e.scrollingDeltaY, "dx": e.scrollingDeltaX])
    }
    override func keyDown(with e: NSEvent) {
        record("pad.keyDown", ["keyCode": e.keyCode, "chars": e.charactersIgnoringModifiers ?? "",
                               "mods": modifierNames(e.modifierFlags)])
    }
}

final class MatrixDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    let button = NSButton(title: "Tap", target: nil, action: nil)
    let check = NSButton(checkboxWithTitle: "Flag", target: nil, action: nil)
    let field = NSTextField(frame: .zero)
    let slider = NSSlider(value: 2, minValue: 0, maxValue: 10, target: nil, action: nil)
    let pad = PadView(frame: .zero)
    let scroll = NSScrollView(frame: .zero)
    var window: NSWindow?

    func applicationDidFinishLaunching(_ note: Notification) {
        let win = NSWindow(contentRect: NSRect(x: 260, y: 200, width: 460, height: 620),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "WaiMatrixTarget"

        button.target = self
        button.action = #selector(tapped)
        button.setAccessibilityIdentifier("mx.button")
        check.target = self
        check.action = #selector(flagged)
        check.setAccessibilityIdentifier("mx.check")
        field.placeholderString = "Text"
        field.delegate = self
        field.setAccessibilityIdentifier("mx.field")
        slider.target = self
        slider.action = #selector(slid)
        slider.setAccessibilityIdentifier("mx.slider")

        let lines = (1...120).map { "line \($0)" }.joined(separator: "\n")
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        text.string = lines
        text.isEditable = false
        text.setAccessibilityIdentifier("mx.text")
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.setAccessibilityIdentifier("mx.scroll")
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)

        let root = NSStackView(views: [button, check, field, slider, pad, scroll])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        for (v, w, h) in [(field as NSView, 260.0, 24.0), (slider, 260.0, 24.0),
                          (pad, 420.0, 160.0), (scroll, 420.0, 180.0)] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: w).isActive = true
            v.heightAnchor.constraint(equalToConstant: h).isActive = true
        }
        win.contentView = root

        let menu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(appItem)
        let mx = NSMenuItem()
        let mxMenu = NSMenu(title: "Matrix")
        let ping = NSMenuItem(title: "Ping", action: #selector(pinged), keyEquivalent: "p")
        ping.keyEquivalentModifierMask = [.command, .shift]
        ping.target = self
        mxMenu.addItem(ping)
        let plain = NSMenuItem(title: "Plain Item", action: #selector(plainPicked), keyEquivalent: "")
        plain.target = self
        mxMenu.addItem(plain)
        mx.submenu = mxMenu
        menu.addItem(mx)
        NSApp.mainMenu = menu

        // 只把窗口排到自己 app 的最前,不激活 app、不抢用户前台。
        win.orderFrontRegardless()
        window = win
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: NSWindow.didMoveNotification, object: win)
        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged),
                                               name: NSWindow.didResizeNotification, object: win)
        NotificationCenter.default.addObserver(self, selector: #selector(windowMini),
                                               name: NSWindow.didMiniaturizeNotification, object: win)
        startPolling()
        let screenH = NSScreen.main?.frame.height ?? 0
        // 顶左原点的窗口边框,供测试脚本把屏幕点换算成截图像素。
        record("ready", ["x": win.frame.minX, "y": screenH - win.frame.maxY,
                         "w": win.frame.width, "h": win.frame.height])
    }

    // 程序化写入(AXValue 直写、AX 选区)不触发控件回调,靠轮询把终值落盘。
    var lastPolled: [String: String] = [:]
    func startPolling() {
        Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            let sel = (self.field.currentEditor() as? NSTextView)?.selectedRange()
            let now: [String: String] = [
                "field": self.field.stringValue,
                "slider": String(self.slider.doubleValue),
                "check": String(self.check.state.rawValue),
                "selection": sel.map { "\($0.location),\($0.length)" } ?? "",
            ]
            for (k, v) in now where self.lastPolled[k] != v {
                if self.lastPolled[k] != nil { record("poll." + k, ["value": v]) }
                self.lastPolled[k] = v
            }
        }
    }

    @objc func tapped() { record("button.action") }
    @objc func flagged() { record("check.action", ["state": check.state.rawValue]) }
    @objc func slid() { record("slider.action", ["value": slider.doubleValue]) }
    @objc func pinged() { record("menu.ping") }
    @objc func plainPicked() { record("menu.plain") }
    @objc func scrolled() { record("scroll.bounds", ["y": Int(scroll.contentView.bounds.minY)]) }
    @objc func windowChanged() {
        guard let f = window?.frame else { return }
        record("window.frame", ["x": f.minX, "w": f.width, "h": f.height])
    }
    @objc func windowMini() { record("window.miniaturized") }

    func controlTextDidChange(_ obj: Notification) {
        record("field.changed", ["value": field.stringValue])
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        record("field.endEditing", ["value": field.stringValue])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = MatrixDelegate()
app.delegate = delegate
app.run()
