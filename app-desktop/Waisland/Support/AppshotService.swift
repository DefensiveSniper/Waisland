import AppKit
import ApplicationServices

/// Appshot —— 一键把「当前前台 app 的样子」抓给 wai。
///
/// 借鉴 Codex Computer Use 的 Appshot:用户**同时按下左右两个 ⌘ 键**(或日后从 + 菜单),
/// 即把前台窗口截一张图,作为附件塞进岛的输入框,用户随手问一句即可。这给了「叼一下当前
/// 屏幕状态丢给助手」的顺手入口。
///
/// 触发用全局 `flagsChanged` 监听 + 设备相关修饰位(左 ⌘ = 0x8,右 ⌘ = 0x10)判定「两个
/// ⌘ 同时按下」——干净、无歧义,且不拦截普通快捷键。截图用 `screencapture -R`(非交互、按
/// AX 读到的前台窗口矩形),不引入私有 API。全程本机。
@MainActor
final class AppshotService {
    static let shared = AppshotService()

    /// 抓到图后的回调:交给 AppDelegate 把它附到输入框并召唤岛。
    var onCapture: ((URL) -> Void)?

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var selectingRegion = false
    private var armed = false          // 防抖:两键同时按下只触发一次,松开才复位

    /// 左/右 ⌘ 的设备相关修饰位(`NX_DEVICELCMDKEYMASK` / `NX_DEVICERCMDKEYMASK`)。
    private let leftCmdBit: UInt = 0x8
    private let rightCmdBit: UInt = 0x10

    private init() {}

    // MARK: - 生命周期

    func startIfEnabled() {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.appshotEnabled) else { return }
        start()
    }

    func start() {
        guard globalMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] ev in
            Task { @MainActor in self?.handleFlags(ev) }
        }
        // 本地监听:当岛/设置窗口在前台时,组合键同样生效。
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] ev in
            Task { @MainActor in self?.handleFlags(ev) }
            return ev
        }
    }

    func stop() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        armed = false
    }

    /// 设置里切换开关后调用:按当前开关状态重新挂/摘监听。
    func reload() {
        stop()
        startIfEnabled()
    }

    // MARK: - 触发判定

    private func handleFlags(_ event: NSEvent) {
        let raw = event.cgEvent?.flags.rawValue ?? UInt64(event.modifierFlags.rawValue)
        let bothCmd = (UInt(truncatingIfNeeded: raw) & leftCmdBit) != 0
            && (UInt(truncatingIfNeeded: raw) & rightCmdBit) != 0
        if bothCmd {
            guard !armed else { return }       // 仍按着 → 不重复触发
            armed = true
            capture()
        } else {
            armed = false                       // 任一键松开 → 复位,允许下次触发
        }
    }

    // MARK: - 截图

    private func capture() {
        // 排除 Waisland 自己(用户多半想截别的 app)。
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let rect = Self.frontWindowRect(pid: front.processIdentifier)

        var args = ["-x", "-o"]                  // -x 静音、-o 不要窗口阴影
        if let r = rect {
            args.append("-R\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))")
        }
        runCapture(args) { [weak self] url in
            if let url { self?.onCapture?(url) }
        }
    }

    /// 系统只允许框选，坐标换算和不同缩放比例的显示器均交给系统处理。
    func captureRegion(completion: @escaping @MainActor (URL?) -> Void) {
        guard !selectingRegion else { return }
        selectingRegion = true
        runCapture(["-i", "-s", "-x"]) { [weak self] url in
            self?.selectingRegion = false
            completion(url)
        }
    }

    private func runCapture(_ args: [String], completion: @escaping @MainActor (URL?) -> Void) {
        guard let url = try? PastedImageStore.newPasteURL() else { completion(nil); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = args + [url.path]
        p.terminationHandler = { proc in
            let saved = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
            if !saved { try? FileManager.default.removeItem(at: url) }
            Task { @MainActor in completion(saved ? url : nil) }
        }
        do { try p.run() } catch {
            AppDelegate.logEK("appshot: screencapture 启动失败 \(error.localizedDescription)")
            completion(nil)
        }
    }

    /// 前台 app 聚焦窗口的屏幕矩形(AX 左上原点,与 `screencapture -R` 一致)。失败 → nil
    /// (退化为整屏截图)。用公开 AX 属性,无私有 API。
    private static func frontWindowRect(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        let win = winRef as! AXUIElement

        func axValue(_ attr: String, _ type: AXValueType) -> AnyObject? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, attr as CFString, &ref) == .success else { return nil }
            return ref
        }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard let posVal = axValue(kAXPositionAttribute, .cgPoint),
              let sizeVal = axValue(kAXSizeAttribute, .cgSize),
              AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width > 1, size.height > 1 else { return nil }
        return CGRect(origin: pos, size: size)
    }
}
