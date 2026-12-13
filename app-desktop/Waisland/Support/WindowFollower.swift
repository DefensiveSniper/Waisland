import AppKit
import ApplicationServices

/// 盯住一个**具体窗口**的位置/层序变化，变了就立刻回调。
///
/// 为什么不是定时轮询：可感知层此前用 0.4s 定时器跟随，用户实测「切前后台、拖窗口都有
/// 明显延迟」。上游 CUAService 用的是 AX 通知（二进制里实证到 `AXApplicationActivated` /
/// `AXApplicationHidden` / `AXFocusedWindowChanged` / `AXMainWindowChanged` /
/// `AXWindowMiniaturized` / `AXUIElementDestroyed`）配合 `DisplayLinkAnimationDriver`。
/// 这里取同一路子：AX 通知给**即时**响应，另留一条慢兜底定时器兜住 AX 漏报的情况。
///
/// 需要辅助功能授权（岛本身有）。授权缺失时退化为纯定时器，不报错。
@MainActor
final class WindowFollower {

    private var observer: AXObserver?
    private var app: AXUIElement?
    private var pid: pid_t?
    private var fallback: Timer?
    private var activation: NSObjectProtocol?
    private var onChange: (() -> Void)?

    /// 拖动窗口时 AX 会连发大量 moved 通知；实际重画很便宜（一次几何 + 一次窗口号查询），
    /// 但仍按一帧节流，避免在 120Hz 屏上无谓地刷。
    private var pending = false

    deinit {
        // 观察者与 runloop 源必须显式摘掉，否则目标 app 退出后仍留着回调。
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                  AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
    }

    /// 开始盯住 `pid` 这个 app。窗口移动/缩放/主窗切换/前后台变化都会触发 `onChange`。
    func follow(pid: pid_t, onChange: @escaping () -> Void) {
        if self.pid == pid, observer != nil { self.onChange = onChange; return }
        stop()
        self.pid = pid
        self.onChange = onChange

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<WindowFollower>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in me.coalesce() }
        }
        if AXObserverCreate(pid, callback, &obs) == .success, let obs {
            let element = AXUIElementCreateApplication(pid)
            let me = Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXWindowMovedNotification, kAXWindowResizedNotification,
                         kAXMainWindowChangedNotification, kAXFocusedWindowChangedNotification,
                         kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                         kAXApplicationActivatedNotification, kAXApplicationHiddenNotification,
                         kAXApplicationShownNotification] {
                AXObserverAddNotification(obs, element, name as CFString, me)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(),
                               AXObserverGetRunLoopSource(obs), .defaultMode)
            observer = obs
            app = element
        }

        // 别家 app 的激活会改变叠放，但不会发目标 app 的 AX 通知 —— 单独订阅。
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.coalesce() } }

        // 慢兜底：AX 对某些 app（Electron/自绘）漏报窗口移动，且叠放变化没有通用通知。
        fallback = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onChange?() }
        }
        onChange()
    }

    func stop() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                  AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        app = nil
        pid = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        fallback?.invalidate(); fallback = nil
        onChange = nil
    }

    private func coalesce() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.onChange?()
        }
    }
}
