import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

/// P0-B 画面帧传感器（PRD B1-B4）：与 ActivityObserver 写事件同一时机，后台抓
/// **焦点窗口**缩略帧（长边 ≤1024），做两件事：
///   ① OCR 补位（B2）：事件的 AX 文本为空/过短（微信/视频播放器/游戏等无 AX app）时，
///      帧过 Vision 文字识别，结果以 `{ts, app, ocr}` 行追加 events.jsonl——rollup 渲染为
///      屏上文字证据（⌗«…»），与 AX text 同级 UNTRUSTED。AX 有文本时不重复采。
///   ② 关键帧（B3）：dHash 与上一保留帧比对，变化显著才存 `frames/<ts>.jpg`
///      （≤150KB，每 10min 桶至多 9 张，不上行时 3 张），旁边写一份 `<ts>.json`（应用、窗口标题、时间）。
///      窗口关闭后由 FrameGrid 拼成一张宫格交给 rollup；随所在窗口摘要**成功后即弃**（rollup 负责删）。
///
/// 暂停：三闸（SensorGates）。另供 B4 idle 探针：人键鼠空闲但画面仍在演进（无声视频）
/// 时的低成本判定。
@MainActor
final class FrameSensor {
    static let shared = FrameSensor()
    private init() {}

    private var captureInFlight = false
    /// B3 关键帧状态：上一保留帧的 dHash + 每 10min 桶已存张数。
    private var lastKeptHash: UInt64 = 0
    private var bucketStart = 0
    private var bucketCount = 0
    /// B4 idle 探针状态：上次探针指纹与「画面最近一次变化」时刻。
    private var probeHash: UInt64 = 0
    private var lastProbeAt = Date.distantPast
    private var lastEvolveAt = Date.distantPast
    /// 今日已存关键帧计数（设置页动态预览用，进程内近似即可）。
    private(set) var keyframesToday = 0

    private let root = AppPaths.skysightRoot
    private var framesDir: URL { Self.framesDirectory }

    private let maxLongEdge: CGFloat = 1024
    /// dHash 汉明距阈值：≥12/64 视为画面显著变化（对齐均衡压缩线的经验粒度）。
    private let keyframeHammingMin = 12
    /// 每 10 分钟至多 9 帧,正好铺满一张 3×3 宫格;不上行时没有宫格,回到 3 帧。
    private var maxKeyframesPerBucket: Int { uploading ? 9 : 3 }
    /// 150KB 让 1024 长边的文字类窗口停在 0.55 质量档;50KB 时多数掉到 0.22,密的窗口整帧被丢。
    private let keyframeMaxBytes = 150 * 1024

    /// 关键帧目录,岛在启动 rollup 前也要据此补拼宫格。
    nonisolated static var framesDirectory: URL {
        AppPaths.skysightRoot.appendingPathComponent("frames", isDirectory: true)
    }

    private var enabled: Bool {
        let d = UserDefaults.standard
        return d.bool(forKey: SettingsKeys.skysightEnabled)
            && d.bool(forKey: SettingsKeys.skysightFramesEnabled)
    }

    /// 「随摘要上行画面帧」开着:关键帧会拼成宫格发给后台摘要模型。关着时关键帧只在本地用(如 /teach 的步骤配图)。
    private var uploading: Bool {
        UserDefaults.standard.bool(forKey: SettingsKeys.skysightFramesUpload)
    }

    /// 设置页动态预览用状态。
    var statusText: String {
        guard enabled else { return "未启用" }
        return keyframesToday > 0 ? "在岗，今天记了 \(keyframesToday) 张关键帧" : "在岗"
    }

    // MARK: - 事件同时机捕获（ActivityObserver 调）

    /// 每写一条活动事件调一次：后台抓焦点窗口帧 → OCR 补位 + 关键帧判定。
    /// `hasAXText` = 该事件已带有效 AX 文本（此时跳过 OCR，只做关键帧——OCR 是补位不是替代）。
    func captureForEvent(pid: pid_t, appName: String, title: String, hasAXText: Bool, at date: Date) {
        guard enabled, !captureInFlight else { return }
        guard !SensorGates.contentBlocked() else { return }
        captureInFlight = true
        let wantOCR = !hasAXText
        // ★ detached:本类是 @MainActor,普通 Task 会继承主线程 —— dHash、Vision OCR(0.3–0.7s)
        // 就全跑在主线程上,切 app 时恰逢岛收起动画,表现为「收起卡一下」。
        Task.detached(priority: .utility) { [weak self] in
            defer { Task { @MainActor in self?.captureInFlight = false } }
            guard let self else { return }
            guard let image = await Self.captureFocusWindow(pid: pid, title: title,
                                                            maxLongEdge: self.maxLongEdge) else { return }
            let hash = Self.dHash(image)
            let ocr = wantOCR ? Self.recognizeText(image) : nil
            await MainActor.run {
                self.handleCaptured(image: image, hash: hash, ocr: ocr,
                                    appName: appName, title: title, at: date)
            }
        }
    }

    private func handleCaptured(image: CGImage, hash: UInt64, ocr: String?,
                                appName: String, title: String, at date: Date) {
        // OCR 行进 events.jsonl（B2）：与 ActivityObserver 同在主线程追加，天然串行不坏行。
        if let ocr, !ocr.isEmpty {
            appendOCRRow(app: appName, ocr: ocr, at: Date())
        }
        maybeKeepKeyframe(image: image, hash: hash, appName: appName, title: title, at: date)
        // 事件时机的帧也喂 B4「画面在演进」信号（有事件本就说明活跃，此处只刷新基线）。
        if hash != probeHash { lastEvolveAt = Date() }
        probeHash = hash
    }

    /// B3：dHash 显著变化才保留；每桶 ≤9 张（不上行时 ≤3）；JPEG ≤150KB（两档降质重试）；旁写元数据。
    private func maybeKeepKeyframe(image: CGImage, hash: UInt64, appName: String, title: String,
                                   at date: Date) {
        let ts = Int(date.timeIntervalSince1970)
        let bucket = ts / 600 * 600
        if bucket != bucketStart {
            bucketStart = bucket
            bucketCount = 0
            // 换桶:上一个窗口已经关了,给它拼宫格(未过沉淀期的会留到 rollup 启动前那一次)。
            // 不上行就不拼:宫格只给摘要模型看。
            if uploading {
                let dir = framesDir
                DispatchQueue.global(qos: .utility).async { FrameGrid.composePending(in: dir) }
            }
        }
        guard bucketCount < maxKeyframesPerBucket else { return }
        if lastKeptHash != 0, Self.hamming(hash, lastKeptHash) < keyframeHammingMin { return }
        // 判定在主线程(状态串行),JPEG 编码与落盘挪到后台:编码一张大图要几到几十毫秒。
        lastKeptHash = hash
        bucketCount += 1
        keyframesToday += 1
        let dir = framesDir, maxBytes = keyframeMaxBytes
        DispatchQueue.global(qos: .utility).async {
            guard let jpeg = Self.encodeJPEG(image, maxBytes: maxBytes) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("\(ts).jpg")
            // 元数据先落盘:宫格只拼已关闭的窗口,见到 jpg 时 json 一定已在。
            FrameGrid.writeSidecar(.init(ts: ts, app: appName, title: title), beside: file)
            try? jpeg.write(to: file)
        }
    }

    /// OCR 行：`{ts, app, ocr}` 追加 events.jsonl。字段级安全（单行化/防伪装行）由
    /// rollup 的 _clean 在渲染期统一处理；这里只截长（≤200 字符，B2 约定）。
    private func appendOCRRow(app: String, ocr: String, at date: Date) {
        let obj: [String: Any] = [
            "ts": Self.tsFormatter.string(from: date),
            "app": app,
            "ocr": String(ocr.prefix(200)),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)
        let url = root.appendingPathComponent("events.jsonl")
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: line); _ = try? h.close()
        } else {
            try? line.write(to: url)
        }
    }

    // MARK: - B4 idle 探针（ActivityObserver 空闲分支调）

    /// 人空闲但画面可能在演进（无声视频/放映）：低成本指纹探针，90s 节流，只算 dHash
    /// 不 OCR 不存帧。结果异步落 `lastEvolveAt`，由 `contentEvolving` 消费（最迟晚一拍）。
    func kickIdleProbe(pid: pid_t, title: String) {
        guard enabled, !captureInFlight else { return }
        guard Date().timeIntervalSince(lastProbeAt) > 90 else { return }
        guard !SensorGates.contentBlocked() else { return }
        lastProbeAt = Date()
        captureInFlight = true
        // ★ detached:本类是 @MainActor,普通 Task 会继承主线程 —— dHash、Vision OCR(0.3–0.7s)
        // 就全跑在主线程上,切 app 时恰逢岛收起动画,表现为「收起卡一下」。
        Task.detached(priority: .utility) { [weak self] in
            defer { Task { @MainActor in self?.captureInFlight = false } }
            guard let self else { return }
            guard let image = await Self.captureFocusWindow(pid: pid, title: title,
                                                            maxLongEdge: 512) else { return }
            let hash = Self.dHash(image)
            await MainActor.run {
                if hash != self.probeHash, self.probeHash != 0 { self.lastEvolveAt = Date() }
                self.probeHash = hash
            }
        }
    }

    /// 画面最近（240s 内）是否演进过——覆盖两次探针周期，探针异步落地的滞后被窗口吸收。
    var contentEvolving: Bool { Date().timeIntervalSince(lastEvolveAt) < 240 }

    // MARK: - 捕获与识别（后台线程）

    /// 焦点窗口截图：按 pid + 标题匹配（标题缺失时取该 pid 最大的 layer-0 在屏窗口）。
    /// SCShareableContent 每次现查——事件节奏 ≥8s，查询开销可忽略；窗口 id 缓存反而会腐坏。
    nonisolated private static func captureFocusWindow(pid: pid_t, title: String,
                                           maxLongEdge: CGFloat) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true) else { return nil }
        let mine = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0
                && $0.frame.width > 80 && $0.frame.height > 60
        }
        guard !mine.isEmpty else { return nil }
        let window = (title.isEmpty ? nil : mine.first { ($0.title ?? "") == title })
            ?? mine.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        guard let window else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(1.0, maxLongEdge / max(window.frame.width, window.frame.height))
        config.width = max(64, Int(window.frame.width * scale))
        config.height = max(64, Int(window.frame.height * scale))
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                           configuration: config)
    }

    /// Vision 文字识别（.accurate：中文必须 accurate，fast 只认拉丁系）。约 0.3-0.7s，
    /// 已在后台线程。输出按阅读序拼接、空白归一。
    nonisolated private static func recognizeText(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image)
        guard (try? handler.perform([request])) != nil else { return nil }
        let parts = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - dHash / JPEG

    /// 9×8 灰度差分哈希（64 bit）：相邻像素亮度比较，对缩放/压缩稳健，够做「显著变化」判定。
    nonisolated private static func dHash(_ image: CGImage) -> UInt64 {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                hash <<= 1
                if pixels[y * w + x] > pixels[y * w + x + 1] { hash |= 1 }
            }
        }
        return hash
    }

    nonisolated private static func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    /// JPEG 编码并压到字节上限内（0.55 → 0.35 → 0.22 三档降质，仍超限则放弃本帧）。
    nonisolated private static func encodeJPEG(_ image: CGImage, maxBytes: Int) -> Data? {
        for quality in [0.55, 0.35, 0.22] {
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, image, [
                kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            if data.length <= maxBytes { return data as Data }
        }
        return nil
    }

    private static let tsFormatter = ISO8601DateFormatter()
}
