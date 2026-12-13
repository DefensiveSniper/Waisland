// CEF 内嵌试验的宿主:形状照 Waisland(accessory 应用、自己跑 app.run()、浏览器挂在窗口右侧的面板里)。
// 由 drive.py 经 stdin/stdout 驱动:每行一条 JSON 命令,输出每行 `@@<kind> <json>`。
import AppKit
import SpikeBridge
import Foundation
import Security

// MARK: 参数

struct Options {
    var cache = ""
    var url = "about:blank"
    var mockKeychain = false
    var keychainService: String?
    var keychainAccount: String?
    var noKeychainUI = false
    var seedKeychain: String?   // 启动前自己删掉重建这一项(值),让 ACL 钉在当前构建上
    var sandbox = true
    var lazy = false
    var noCEF = false
    var noFront = false
}

var opts = Options()
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--cache": opts.cache = it.next() ?? ""
    case "--url": opts.url = it.next() ?? opts.url
    case "--mock-keychain": opts.mockKeychain = true
    case "--keychain-service": opts.keychainService = it.next()
    case "--keychain-account": opts.keychainAccount = it.next()
    case "--no-keychain-ui": opts.noKeychainUI = true
    case "--seed-keychain": opts.seedKeychain = it.next()
    case "--no-sandbox-host": opts.sandbox = false
    case "--lazy": opts.lazy = true
    case "--no-cef": opts.noCEF = true
    case "--no-front": opts.noFront = true
    default: break   // Chromium 自己的开关原样留给它
    }
}

func emit(_ kind: String, _ payload: String) {
    FileHandle.standardOutput.write(("@@\(kind) \(payload)\n").data(using: .utf8)!)
}

func json(_ obj: Any) -> String {
    (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
}

// MARK: 钥匙串

@discardableResult
func seedKeychain(service: String, account: String, value: String) -> [String: Int32] {
    let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                               kSecAttrService as String: service,
                               kSecAttrAccount as String: account]
    let deleted = SecItemDelete(base as CFDictionary)
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    let added = SecItemAdd(add as CFDictionary, nil)
    return ["delete": deleted, "add": added]
}

// MARK: 应用

let app = CEFSpikeApplication.shared
app.setActivationPolicy(.accessory)

if opts.noKeychainUI {
    // 本进程里钥匙串一律不弹框:要弹框的读取直接失败(errSecInteractionNotAllowed),试验不打扰屏幕
    SecKeychainSetUserInteractionAllowed(false)
}
if let seed = opts.seedKeychain, let service = opts.keychainService, let account = opts.keychainAccount {
    emit("seed", json(seedKeychain(service: service, account: account, value: seed)))
}

let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 980, height: 640),
                      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
window.title = "CEF 内嵌试验"
window.isReleasedWhenClosed = false
let content = NSView(frame: window.contentLayoutRect)
window.contentView = content
// 右侧面板:浏览器挂在这里,和 Waisland 的右侧面板一样是窗口里的一块子视图
let panel = NSView(frame: NSRect(x: 380, y: 0, width: 600, height: 640))
panel.autoresizingMask = [.width, .height]
content.addSubview(panel)
if !opts.noFront { window.orderFrontRegardless() }   // 显示但不激活应用、不抢键盘焦点

func startCEF() {
    guard CEFHost.loadFramework() else {
        emit("fatal", json(["error": "loadFramework"]))
        exit(2)
    }
    let o = CEFHostOptions()
    o.rootCachePath = opts.cache
    o.keychainService = opts.keychainService
    o.keychainAccount = opts.keychainAccount
    o.mockKeychain = opts.mockKeychain
    o.sandbox = opts.sandbox
    emit("stage", json(["at": "beforeInit", "state": state()]))
    let t0 = Date()
    let ok = CEFHost.start(with: o) { kind, payload in
        if kind == "ready" { emit("stage", json(["at": "browserReady", "state": state()])) }
        emit(kind, payload)
    }
    guard ok else {
        emit("fatal", json(["error": "CefInitialize"]))
        exit(3)
    }
    emit("initialized", json(["ms": Int(Date().timeIntervalSince(t0) * 1000)]))
    emit("stage", json(["at": "afterInit", "state": state()]))
    CEFHost.createBrowser(in: panel, url: opts.url)
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidBecomeActive(_ notification: Notification) {
        emit("stage", json(["at": "didBecomeActive", "stack": Thread.callStackSymbols.prefix(14).joined(separator: "\n")]))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        emit("stage", json(["at": "didFinishLaunching", "state": state()]))
        // --lazy:应用先跑起来,过一秒才初始化 CEF(验证可以等用到浏览器时再起 Chromium)
        if opts.noCEF {
            // 对照组:不启动 CEF
        } else if opts.lazy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { startCEF() }
        } else {
            startCEF()
        }
        startReadingCommands()
    }
}

// MARK: 命令

var detachedView: NSView?
let parkWindow: NSWindow = {
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 640), styleMask: [.borderless],
                     backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    return w
}()

func state() -> [String: Any] {
    let loc = NSEvent.mouseLocation
    let view = CEFHost.browserView()
    return ["cursor": [loc.x, loc.y],
            "frontmost": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "",
            "appActive": NSApp.isActive,
            "windowVisible": window.isVisible,
            "windowKey": window.isKeyWindow,
            "viewInWindow": view?.window != nil,
            "viewInMainWindow": view?.window === window,
            "pid": ProcessInfo.processInfo.processIdentifier]
}

func handle(_ line: String) {
    guard let data = line.data(using: .utf8),
          let cmd = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let name = cmd["cmd"] as? String else { return }
    switch name {
    case "cdp":
        let msg: String
        if let text = cmd["msg"] as? String { msg = text } else { msg = json(cmd["msg"] ?? [:]) }
        if !CEFHost.sendDevTools(msg) { emit("error", json(["cmd": "cdp", "error": "send failed"])) }
    case "state":
        emit("state", json(state()))
    case "hide":
        window.orderOut(nil); emit("state", json(state()))
    case "show":
        window.orderFrontRegardless(); emit("state", json(state()))
    case "detach":
        // 模拟右侧面板收起:浏览器视图离开窗口,但浏览器本身留着
        if let v = CEFHost.browserView() { detachedView = v; v.removeFromSuperview() }
        emit("state", json(state()))
    case "attach":
        if let v = detachedView { v.frame = panel.bounds; panel.addSubview(v); detachedView = nil }
        CEFHost.setBrowserHidden(false)
        emit("state", json(state()))
    case "park":
        // 收起面板时把浏览器视图挪进一个从不显示的停放窗口,不让它脱离窗口
        if let v = CEFHost.browserView() {
            v.removeFromSuperview()
            v.frame = parkWindow.contentView!.bounds
            parkWindow.contentView!.addSubview(v)
            detachedView = v
        }
        emit("state", json(state()))
    case "detachHidden":
        // 收起面板时同时告诉 Chromium 浏览器藏起来了
        if let v = CEFHost.browserView() { detachedView = v; v.removeFromSuperview() }
        CEFHost.setBrowserHidden(true)
        emit("state", json(state()))
    case "load":
        CEFHost.loadURL(cmd["url"] as? String ?? "about:blank")
    case "quit":
        if opts.noCEF { emit("bye", "{}"); exit(0) }
        CEFHost.shutdown { emit("bye", "{}"); exit(0) }
    default:
        emit("error", json(["cmd": name, "error": "unknown"]))
    }
}

func startReadingCommands() {
    Thread.detachNewThread {
        while let line = readLine() {
            DispatchQueue.main.async { handle(line) }
        }
        // 驱动方断开就收尾退出
        DispatchQueue.main.async { CEFHost.shutdown { exit(0) } }
    }
}

let delegate = Delegate()
app.delegate = delegate
app.run()
