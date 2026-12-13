import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreImage

/// 「教我做」视觉关键帧的**捕获会话**（L2 · 非 AX 视觉操作轨迹，Phase 2）。
///
/// **Phase 1 → Phase 2**：Phase 1 在 tap 回调里**同步** `CGWindowListCreateImage` 抓整窗（卡主线程 +
/// 弃用 API）。Phase 2 改用 ScreenCaptureKit 常驻一条**具体窗口**的捕获流，后台队列只留「最新一帧」在
/// 内存；动作发生时**不抓图、只读缓冲**（瞬时、不 block）。
///
/// **按具体窗口（windowID）而非 app（pid）定位**：多窗口应用里，用户点同一 app 的**另一个**窗口时，
/// 若只按 pid 匹配会拿错窗口的像素、却按另一窗口的矩形画红圈（图和标记都错位）。所以跟踪键是
/// `CGWindowID`，抓帧对准**点击点所在的那个窗口**（`windowAt`）。
///
/// **保证不丢帧**：流未热（刚启动 / 刚切窗口的空档）→ 本次一次性同步兜底截图（仅空档偶发，稳态全 SCK）。
/// **不复活**：`stop()` 置 `running=false` 并取消在途建流任务；异步 `startCapture()` 完成后会校验
/// `running`/取消态，停后一律丢弃新流、不写回（否则录制结束后仍在捕获 = 资源泄漏 + 隐私越界）。
@MainActor
final class VisualRecordingSession {

    private var stream: SCStream?
    private var sink: FrameSink?
    private var targetWindowID: CGWindowID?   // 当前流对准的**具体窗口**
    private var running = false               // 录制期 true;stop 置 false
    /// **代际令牌**:start / stop / 每次 retarget 都 +1。每个建流任务创建时捕获自己的 gen,之后每次 await
    /// 后都校验 `gen == generation`(且 running)——只有仍是「当前的建流意图」的任务才可写回流/清理句柄。
    /// 这样即便旧任务被 stop/新录制/切窗超越后才恢复,它的 gen 已过期 → 一律作废、绝不碰共享状态(防复活)。
    private var generation = 0
    private var retargetTask: Task<Void, Never>?
    private let ciContext = CIContext(options: nil)
    private let sinkQueue = DispatchQueue(label: "waisland.teach.sck", qos: .userInitiated)

    nonisolated private static let capWidth: CGFloat = 1800

    // MARK: - 生命周期

    /// 录制开始：前台是别的 app 就预热对准它当前窗口；是岛自己（/teach 时通常如此）则不预热
    /// （用户马上会切到目标 app，首个动作据点击点重定向，那一下走同步兜底、不丢帧）。
    func start() {
        generation += 1; running = true      // 换代:此前任何在途任务据此失效
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let w = Self.frontWindow(pid: front.processIdentifier) {
            retarget(to: w.id)
        }
    }

    /// 录制结束 / 作废：换代(令一切在途建流任务失效)、取消最新任务、停流清状态。
    func stop() {
        generation += 1; running = false     // 换代:在途任务恢复后 isCurrent 为假 → 自我作废,不写回
        retargetTask?.cancel(); retargetTask = nil
        let s = stream
        stream = nil; sink = nil; targetWindowID = nil
        if let s { Task { try? await s.stopCapture() } }
    }

    /// 某 gen 的建流任务是否仍是「当前意图」：令牌未被 start/stop/新 retarget 超越,且仍在录制。
    private func isCurrent(_ gen: Int) -> Bool { gen == generation && running }

    // MARK: - 读帧（供 RecordingService 无 AX 锚动作抓关键帧）

    /// 读**指定窗口**（`windowID`）的最新帧，返回图像。`bounds`=该窗口屏幕矩形（冷时同步兜底截这块）。
    /// - 流已对准该窗口且缓冲有帧 → 即时读缓冲（SCK，不 block，稳态）。
    /// - 冷/切了窗口/流刚起没帧 → （`retarget=true` 时）异步重定向（下次热）+ 本次同步兜底（不丢帧）。
    /// `retarget=false`：抓**上一个动作**的「操作后」帧（读历史窗口）——不把流拽走，冷则直接同步兜底。
    func latestFrame(windowID: CGWindowID, bounds: CGRect, retarget doRetarget: Bool = true) -> CGImage? {
        if targetWindowID == windowID, let sink, let px = sink.takeLatest(), let img = cgImage(from: px) {
            return img                                   // 热路径:读缓冲
        }
        if doRetarget, targetWindowID != windowID { retarget(to: windowID) }   // 冷:重定向(下次热)
        return Self.syncFallback(windowID: windowID, bounds: bounds)           // 本次同步兜底,保证不丢帧
    }

    /// 仅把 SCK 捕获流对准目标窗口（不触发兜底截图，供共享指示器维持目标窗口用）。
    func aim(at windowID: CGWindowID) {
        retarget(to: windowID)
    }

    // MARK: - 重定向(跟随具体窗口)

    private func retarget(to windowID: CGWindowID) {
        guard running, targetWindowID != windowID else { return }
        generation += 1                    // 换代:超越任何更早的在途建流任务(它们恢复后会自我作废)
        let gen = generation               // 本任务的令牌
        retargetTask = Task { [weak self] in await self?.buildStream(for: windowID, gen: gen) }
    }

    /// `gen` = 本任务创建时的令牌。**每次 await 后、写回前**都校验 `isCurrent(gen)`;一旦被 stop / 新录制 /
    /// 新 retarget 超越(gen 过期)或已停录,就作废、**不碰任何共享状态**(stream / targetWindowID / retargetTask)。
    /// 只有仍当前的任务能写回流——彻底堵住「旧任务恢复后写回旧窗口流 / 清掉别人的句柄」。
    private func buildStream(for windowID: CGWindowID, gen: Int) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard isCurrent(gen),          // 枚举期间被超越/停录 → 作废
                  let win = content.windows.first(where: { $0.windowID == windowID }) else { return }

            let cfg = SCStreamConfiguration()
            let s = min(2.0, Self.capWidth / max(1, win.frame.width))   // 降采样到上限
            cfg.width = max(1, Int(win.frame.width * s))
            cfg.height = max(1, Int(win.frame.height * s))
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 12)   // ~12fps 足够「最新帧」
            cfg.showsCursor = false                                       // 光标不入帧(红圈已标点击点)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.queueDepth = 3

            let newSink = FrameSink()
            let newStream = SCStream(filter: SCContentFilter(desktopIndependentWindow: win),
                                     configuration: cfg, delegate: newSink)
            try newStream.addStreamOutput(newSink, type: .screen, sampleHandlerQueue: sinkQueue)
            try await newStream.startCapture()

            // ⚠️ 起流也是异步的:期间可能已被超越/停录 → **丢弃**新流,绝不写回(核心防复活闸)。
            guard isCurrent(gen) else { try? await newStream.stopCapture(); return }
            let old = stream                        // 起好新流才切,减小空档
            stream = newStream; sink = newSink; targetWindowID = windowID
            if let old { Task { try? await old.stopCapture() } }
        } catch {
            // best-effort:失败(权限/枚举/起流)维持现状,读帧走同步兜底,不阻断录制。
        }
    }

    // MARK: - 窗口定位(据点,静态供 RecordingService 用)

    /// 屏幕某点**所在窗口**：id + 屏幕矩形（左上原点、点）+ 属主 pid。CGWindowList 前→后序取**含该点、
    /// layer 0、非自身**的最上层窗口。抓帧要对准**被点的具体窗口**（而非 app 的焦点/最大窗口），多窗口才不错位。
    static func windowAt(_ point: CGPoint) -> (id: CGWindowID, bounds: CGRect, pid: pid_t)? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {   // 前→后序,首个含该点的即最上层
            if let w = windowInfoRect(info, ownerNot: selfPID), w.bounds.contains(point) { return w }
        }
        return nil
    }

    /// app 前台窗口（预热用）：该 app 最上层 layer-0 在屏窗口;无则 nil。
    private static func frontWindow(pid: pid_t) -> (id: CGWindowID, bounds: CGRect)? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in infos {
            if let w = windowInfoRect(info, owner: pid) { return (w.id, w.bounds) }
        }
        return nil
    }

    /// 从一条 CGWindowList 记录解析 (id, bounds, pid)：要求 layer==0、尺寸有效;`owner`/`ownerNot` 过滤属主。
    private static func windowInfoRect(_ info: [String: Any], owner: pid_t? = nil,
                                       ownerNot: pid_t? = nil) -> (id: CGWindowID, bounds: CGRect, pid: pid_t)? {
        guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let num = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let bd = info[kCGWindowBounds as String] as? [String: NSNumber],
              let x = bd["X"]?.doubleValue, let y = bd["Y"]?.doubleValue,
              let w = bd["Width"]?.doubleValue, let h = bd["Height"]?.doubleValue,
              w > 1, h > 1 else { return nil }
        if let owner, pid != owner { return nil }
        if let ownerNot, pid == ownerNot { return nil }
        return (num, CGRect(x: x, y: y, width: w, height: h), pid)
    }

    // MARK: - 转换 + 兜底

    private func cgImage(from px: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: px)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    /// 冷/切换空档的一次性 SCK 同步截图兜底（300ms 上限，避免阻塞事件 tap 回调）。
    private static func syncFallback(windowID: CGWindowID, bounds: CGRect) -> CGImage? {
        let box = CaptureResultBox()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let scWindow = content?.windows.first(where: { $0.windowID == windowID }) else {
                box.finish(nil)
                return
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let cfg = SCStreamConfiguration()
            let scale = min(CGFloat(max(1, filter.pointPixelScale)), Self.capWidth / max(1, bounds.width))
            cfg.width = max(2, Int((scWindow.frame.width * scale).rounded()))
            cfg.height = max(2, Int((scWindow.frame.height * scale).rounded()))
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, _ in
                box.finish(image)
            }
        }
        return box.wait(timeout: 0.3)
    }
}

private final class CaptureResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var image: CGImage?

    func finish(_ img: CGImage?) {
        lock.lock()
        image = img
        lock.unlock()
        sem.signal()
    }

    func wait(timeout: TimeInterval) -> CGImage? {
        guard sem.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return image
    }
}

/// SCStream 帧汇:在 SCK 队列上收帧,只留**最新一帧**的像素缓冲(锁保护,跨队列给主线程读)。
/// 不在此转换(省 12fps 连续转换的 CPU),转换延后到读帧时按需做(动作稀疏,总开销更小)。
private final class FrameSink: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        lock.lock(); latest = px; lock.unlock()
    }

    func takeLatest() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }; return latest
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {}   // 停流由会话侧驱动,这里静默
}
