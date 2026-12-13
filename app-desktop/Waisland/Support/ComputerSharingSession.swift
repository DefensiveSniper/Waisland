import AppKit
import CoreGraphics

/// CU 期间保持一条对**目标窗口**的捕获流，只为让 **macOS 自己的共享指示器**稳定亮着。
///
/// 为什么不自己做画中画：系统状态栏的共享指示器点开就能看到正在共享的画面 —— 那套 UI
/// 由系统提供、永远不会有跟随延迟、也不占屏幕。wai 再实现一份（此前的「岛下垂帘」）是
/// 重复造轮子，已删。
///
/// 这里唯一要做的事是**让指示器别一闪一灭**：CU 的截图是每次 `get_app_state` 拍一张，
/// 系统指示器会跟着亮灭；持有一条常驻流后它就稳定亮着，用户随时点得开。
/// 帧本身丢弃 —— 我们不消费画面，只借这条流的"存在"。
@MainActor
final class ComputerSharingSession {
    static let shared = ComputerSharingSession()

    private let capture = VisualRecordingSession()
    private var running = false
    private var pid: pid_t?
    /// 内核本 turn 绑定的目标窗口(cursor sink 的 `targetWindowId`)—— 指示器画在哪，取决于
    /// 这条流对准了谁，所以必须用**内核正在操作的那个窗口**，不能按 pid 猜。
    private var windowID: CGWindowID?
    /// 目标窗口可能中途换（新开窗口/切标签），慢周期重对一次即可 —— 指示器只关心"有没有
    /// 在捕获"，对准哪个窗口不影响它亮着。
    private var retarget: Timer?

    private init() {}

    func begin(pid: pid_t?, windowID: CGWindowID? = nil) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.computerSharingEnabled),
              let pid else { return }
        if self.pid != pid { self.windowID = nil }   // 换 app：旧窗口号立即作废
        let sameTarget = self.pid == pid && (windowID == nil || windowID == self.windowID)
        if running, sameTarget { return }
        self.pid = pid
        if let windowID { self.windowID = windowID }  // 内核没给就沿用上一次已知的
        if !running { capture.start(); running = true }
        aim()
        if retarget == nil {
            retarget = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.aim() }
            }
        }
    }

    func end() {
        retarget?.invalidate(); retarget = nil
        guard running else { return }
        capture.stop()
        running = false
        pid = nil
        windowID = nil
    }

    /// 把流对准目标窗口（只维护捕获目标，不抓兜底帧）。
    private func aim() {
        guard running, let pid, let win = target(pid: pid) else { return }
        capture.aim(at: win.id)
    }

    /// 优先用内核绑定的那个窗口，拿不到才退回"按 pid 猜最前窗口"。
    ///
    /// **为什么不能只靠猜**：`firstWindow(ofPID:)` 取的是 CGWindowList 里第一个够大的 layer-0
    /// 窗口，选中谁全看 z 序。而系统的共享指示器是钉在**被捕获的那个窗口**上的，一旦对到
    /// app 的幽灵窗口（CEF 应用常挂一堆：网易云音乐实录有 4 个 1800×39、一个 500×500 的离屏
    /// 窗口），指示器就飘到看不见的地方，用户再也找不到"正在被共享的是什么"。
    private func target(pid: pid_t) -> (id: CGWindowID, frame: CGRect)? {
        if let windowID, let frame = WindowVisibility.frame(ofWindow: windowID, ownedBy: pid) {
            return (windowID, frame)
        }
        return WindowVisibility.firstWindow(ofPID: pid)
    }
}
