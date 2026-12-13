// 后台点击基准的靶子:一块带 AX 身份的自绘视图,把收到的鼠标事件与激活变化逐行落盘。
import AppKit

let logPath = ProcessInfo.processInfo.environment["WAI_CLICK_LOG"] ?? NSTemporaryDirectory() + "wai-click-target.log"
FileManager.default.createFile(atPath: logPath, contents: nil)
let logHandle = FileHandle(forWritingAtPath: logPath)!
func log(_ line: String) {
    logHandle.seekToEndOfFile()
    logHandle.write((line + "\n").data(using: .utf8)!)
}

final class Pad: NSView {
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityIdentifier() -> String { "probe.pad" }
    override func accessibilityLabel() -> String? { "probe pad" }
    override func mouseDown(with e: NSEvent) { log("down cc=\(e.clickCount) active=\(NSApp.isActive)") }
    override func mouseUp(with e: NSEvent) { log("up cc=\(e.clickCount)") }
    override func rightMouseDown(with e: NSEvent) { log("rightDown active=\(NSApp.isActive)") }
    override func draw(_ rect: NSRect) {
        NSColor.systemOrange.withAlphaComponent(0.35).setFill()
        bounds.fill()
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ note: Notification) {
        let screen = NSScreen.main!.visibleFrame
        let win = NSWindow(contentRect: NSRect(x: screen.maxX - 380, y: screen.minY + 40, width: 340, height: 260),
                           styleMask: [.titled], backing: .buffered, defer: false)
        win.title = "WaiClickTarget"
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 260))
        root.addSubview(Pad(frame: NSRect(x: 40, y: 40, width: 260, height: 180)))
        win.contentView = root
        win.orderFrontRegardless()
        window = win
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
            log("didBecomeActive")
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
            log("didResignActive")
        }
        log("ready pid=\(getpid())")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Delegate()
app.delegate = delegate
app.run()
