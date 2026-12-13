// @preconcurrency:AVFoundation 未标注 Sendable,而 AVAudioConverter 的输入块被标成
// @Sendable,于是捕获 AVAudioPCMBuffer 一律告警。该块实际是**同步就地回调**(convert 内联
// 执行、不跨线程),属假阳性;等 Apple 补标注即可去掉。
@preconcurrency import AVFoundation
import AppKit
import Speech

/// P0-A 声音传感器（PRD A1-A5）：全局系统音频 tap → **设备端**转写 → `speech.jsonl`。
///
/// 数据流：`OmniAudioTap`（全局混音、排除自身，16k 单声道 f32）→ 电平门控（无声不起
/// 识别引擎，对位 jarvis「静止不调模型」）→ 逐段转写（语义停顿 3s 或 60s 封顶切段）
/// → A4 去噪（短段/语气词/同 app 900s 窗口内相似段丢弃）→ 追加
/// `~/.wai/evolve/skysight/speech.jsonl`：`{ts, app, dur, speech}`（app = 段开始时的前台 app，
/// 粗归因）。独立文件而非并写 events.jsonl——避免与 ActivityObserver 并发写坏行。
///
/// 转写引擎（A2）：macOS 26+ 用 SpeechAnalyzer/SpeechTranscriber（长语音、离线资产）；
/// 不可用时回退 SFSpeechRecognizer 且强制 `requiresOnDeviceRecognition`。
/// **云端识别永不启用**；麦克风永不采（tap 只采本机播放的声音）。
///
/// 暂停（A5）：排除名单 app 前台 / 锁屏 / secure-input → 丢样本不转写。
@available(macOS 14.4, *)
@MainActor
final class AudioTranscriber {
    static let shared = AudioTranscriber()
    private init() {}

    private let tap = OmniAudioTap()
    private var timer: Timer?
    private var gateBlocked = false

    // 段状态：engine 非 nil = 一段转写在飞。每段一个引擎实例（两条引擎路径生命周期对称）。
    private var engine: SpeechSegmentEngine?
    private var segmentStart: Date?
    private var segmentApp = ""
    /// 最近一次电平过阈的时刻（B4「被动观看」判定的声音信号源，见 `isAudibleRecently`）。
    private var lastAudibleAt = Date.distantPast
    /// 连续静音的起点（nil = 当前有声）。静音 ≥3s 收段并停引擎。
    private var firstSilentAt: Date?
    /// A4 去重基线：最近一条已写段（同 app、900s 窗口内高相似 → 丢弃，治循环播放/副歌）。
    private var lastWritten: (text: String, app: String, at: Date)?

    /// 引擎探测结果（一次性）：优先 SpeechAnalyzer(26+)，locale 不支持/资产装不上回退 SF。
    private enum EngineKind { case pending, analyzer26, sfLegacy, unavailable }
    private var engineKind: EngineKind = .pending
    private var engineProbeStarted = false
    /// 探测代次:每次重置递增,在飞的探测落地前核对,过期语言的结果不写回。
    private var probeGeneration = 0
    /// analyzer 路径选定的 locale = **资产表里的实例**(可能与用户 locale 是变体关系),
    /// 每段建 transcriber 都必须用它。
    private var analyzerLocale: Locale?

    private let root = AppPaths.skysightRoot
    private var speechURL: URL { root.appendingPathComponent("speech.jsonl") }
    private static let tsFormatter = ISO8601DateFormatter()

    /// 电平阈值（线性 RMS，≈ -48dBFS）：系统音量无关（tap 采的是混音前源信号）。
    private let silenceRMS: Float = 0.004
    private let silenceStopS: TimeInterval = 3
    private let maxSegmentS: TimeInterval = 60

    // MARK: - 生命周期

    func startIfEnabled() {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.skysightEnabled),
              d.bool(forKey: SettingsKeys.skysightAudioEnabled) else { return }
        guard timer == nil else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ok = tap.start()
        // 系统音频录制 TCC 无查询 API：把建 tap 成败记下来供权限面展示（唯一可观测信号）。
        d.set(ok, forKey: SettingsKeys.skysightAudioTapGranted)
        guard ok else {
            NSLog("AudioTranscriber: tap 建立失败(系统音频录制未授权?),声音传感器闲置")
            return
        }
        probeEngineOnce()
        tap.onChunk = { [weak self] samples in
            Task { @MainActor in self?.handleChunk(samples) }
        }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Self.dlog("started (tap ok, system-audio → on-device ASR → speech.jsonl)")
    }

    func stop() {
        timer?.invalidate(); timer = nil
        engine?.cancel(); engine = nil; segmentStart = nil
        tap.stop()
    }

    /// 设置开关变更即时生效（设置页 onChange 调用，无需重启）。
    func applySettings() {
        let d = UserDefaults.standard
        let want = d.bool(forKey: SettingsKeys.skysightEnabled)
            && d.bool(forKey: SettingsKeys.skysightAudioEnabled)
        if want, timer == nil { startIfEnabled() }
        if !want, timer != nil { stop() }
    }

    /// 转写语言改变:重置一次性引擎探测(engineKind 按 locale 缓存)并整段重启。
    func localeChanged() {
        guard timer != nil else { return }
        stop()
        probeGeneration &+= 1
        engineProbeStarted = false
        engineKind = .pending
        analyzerLocale = nil
        startIfEnabled()
    }

    /// B4 消费（ActivityObserver）：最近 8s 内是否有系统声音在放 → idle 判「被动观看」。
    var isAudibleRecently: Bool { Date().timeIntervalSince(lastAudibleAt) < 8 }

    /// 设置页动态预览用的一句话状态。
    var statusText: String {
        if timer == nil { return "未启用" }
        switch engineKind {
        case .pending: return "初始化…"
        case .unavailable: return "设备端识别不可用"
        case .analyzer26, .sfLegacy:
            if engine != nil { return "转写中 ♪" }
            return isAudibleRecently ? "听到声音，正在成段" : "安静，等待声音"
        }
    }

    /// 权限面「去授权」动作：建一个探针 tap 立即销毁——TCC 未决时触发系统授权框，
    /// 已拒绝时失败。结果落 `skysight.audioTapGranted` 供面板展示。
    static func probeAudioCaptureAuthorization() -> Bool {
        let probe = OmniAudioTap()
        let ok = probe.start()
        probe.stop()
        UserDefaults.standard.set(ok, forKey: SettingsKeys.skysightAudioTapGranted)
        return ok
    }

    /// 传感器诊断日志 → ~/.wai/evolve/skysight/sensors.log。本 app 的 NSLog 进不了统一日志
    /// (实测 log show 对本进程恒零行),文件是唯一可回查的观测面;只记事件与长度,
    /// 不落转写原文。超 512KB 从头截断。
    static func dlog(_ line: String) {
        let url = AppPaths.skysightRoot.appendingPathComponent("sensors.log")
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > 512 * 1024 {
            try? FileManager.default.removeItem(at: url)
        }
        let data = Data("\(tsFormatter.string(from: Date())) audio: \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: data); _ = try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: - 节拍(1s)

    private func tick() {
        gateBlocked = SensorGates.contentBlocked()
        tap.drainChunk()
        // 段收尾：静音 ≥3s（语义停顿）或段长 ≥60s（封顶，防单段无界）。
        if engine != nil {
            let silentFor = firstSilentAt.map { Date().timeIntervalSince($0) } ?? 0
            let segAge = segmentStart.map { Date().timeIntervalSince($0) } ?? 0
            if silentFor >= silenceStopS || segAge >= maxSegmentS { closeSegment() }
        }
    }

    /// ~1s 一块 16k f32。电平统计恒做（B4 声音信号）；内容只在三闸放行时喂引擎。
    private func handleChunk(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let audible = Self.rms(samples) > silenceRMS
        if audible {
            lastAudibleAt = Date()
            firstSilentAt = nil
        } else if firstSilentAt == nil {
            firstSilentAt = Date()
        }
        if gateBlocked {
            // 三闸命中：丢内容、收掉在飞段（排除 app 的声音不进记忆）。
            closeSegment()
            return
        }
        guard engineKind == .analyzer26 || engineKind == .sfLegacy else { return }
        if engine == nil {
            guard audible else { return }   // 无声不起引擎（A1）
            openSegment()
        }
        engine?.feed(samples)   // 段内静音也喂（≤3s 宽限），帮识别器断句
    }

    // MARK: - 分段

    private func openSegment() {
        let front = NSWorkspace.shared.frontmostApplication
        segmentApp = front?.localizedName ?? front?.bundleIdentifier ?? "?"
        segmentStart = Date()
        switch engineKind {
        case .analyzer26:
            if #available(macOS 26.0, *) {
                engine = AnalyzerSegmentEngine(locale: analyzerLocale ?? preferredLocale())
            }
        case .sfLegacy:
            engine = SFSegmentEngine(locale: preferredLocale())
        case .pending, .unavailable:
            break
        }
        if engine == nil {
            segmentStart = nil
            Self.dlog("openSegment failed (kind=\(engineKind)) — 引擎建不起来")
        }
    }

    private func closeSegment() {
        guard let eng = engine, let start = segmentStart else { return }
        engine = nil
        segmentStart = nil
        let app = segmentApp
        let dur = Date().timeIntervalSince(start)
        // 保活契约:`engine = nil` 后本方法栈帧是引擎唯一强引用,若 completion 不捕获
        // eng,finish() 返回即 dealloc → 引擎内部全是 weak self,isFinal/超时回调全部
        // 落空,completion 永不执行(实测坑:speech.jsonl 一段都写不出)。闭包强捕获
        // eng 形成的临时环由引擎 complete/finish 收尾时清 completion 打破。
        eng.finish { text in
            Task { @MainActor in
                withExtendedLifetime(eng) {}
                AudioTranscriber.shared.writeSegment(text, app: app, start: start, dur: dur)
            }
        }
    }

    private func writeSegment(_ raw: String, app: String, start: Date, dur: TimeInterval) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            Self.dlog("segment empty (app=\(app) dur=\(Int(dur))s) — 引擎无产出")
            return
        }
        guard passesNoiseGate(text, app: app) else {
            Self.dlog("segment dropped by A4 gate (len=\(text.count) app=\(app))")
            return
        }
        Self.dlog("segment written: \(text.count)ch app=\(app) dur=\(Int(dur))s")
        lastWritten = (text, app, Date())
        let obj: [String: Any] = [
            "ts": Self.tsFormatter.string(from: start),
            "app": app,
            "dur": Int(dur.rounded()),
            "speech": text,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = Data((json + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: speechURL) {
            _ = try? h.seekToEnd(); _ = try? h.write(contentsOf: line); _ = try? h.close()
        } else {
            try? line.write(to: speechURL)
        }
    }

    // MARK: - A4 去噪门控

    private func passesNoiseGate(_ text: String, app: String) -> Bool {
        let norm = Self.normalized(text)
        guard norm.count >= 8 else { return false }                      // 短段丢弃
        if norm.allSatisfy({ Self.fillerChars.contains($0) }) { return false }  // 纯语气词
        if let last = lastWritten, last.app == app,
           Date().timeIntervalSince(last.at) < 900,
           Self.similarity(norm, Self.normalized(last.text)) > 0.85 {
            return false   // 循环播放/歌词副歌:同 app、900s 内高相似 → 丢
        }
        return true
    }

    private static let fillerChars: Set<Character> = [
        "呃", "嗯", "哦", "啊", "哈", "唉", "嘿", "噢", "喔", "呀", "哇", "诶", "欸",
    ]

    private static func normalized(_ s: String) -> String {
        let drop = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter { !drop.contains($0) }))
    }

    /// 字符 bigram Jaccard——对中文（无空格）与英文都稳，无需分词。
    private static func similarity(_ a: String, _ b: String) -> Double {
        func grams(_ s: String) -> Set<String> {
            let cs = Array(s)
            guard cs.count > 1 else { return cs.isEmpty ? [] : [String(cs[0])] }
            return Set((0..<(cs.count - 1)).map { String(cs[$0]) + String(cs[$0 + 1]) })
        }
        let ga = grams(a), gb = grams(b)
        guard !ga.isEmpty, !gb.isEmpty else { return 0 }
        return Double(ga.intersection(gb).count) / Double(ga.union(gb).count)
    }

    // MARK: - 引擎探测(一次性)

    private func preferredLocale() -> Locale {
        if let id = UserDefaults.standard.nonEmpty(SettingsKeys.skysightSpeechLocale) {
            return Locale(identifier: id)
        }
        return Locale.current
    }

    private func probeEngineOnce() {
        guard !engineProbeStarted else { return }
        engineProbeStarted = true
        let generation = probeGeneration
        if #available(macOS 26.0, *) {
            let loc = preferredLocale()
            Task { @MainActor in
                // locale 匹配三级:① bcp47 精确;② 同语言**同文字**(likely-subtags 补全后
                // 比 script 段——zh-Hans-US 该配 zh-CN 而不是列表里排前面的 zh-HK/zh-TW,
                // 实测坑:只按 languageCode 模糊会把简体用户配成繁体粤语模型);③ 仅同语言兜底。
                // 选中的是**资产表里的实例**——每段建 transcriber 都用它,不用用户原值。
                let supported = await SpeechTranscriber.supportedLocales
                guard generation == self.probeGeneration else { return }
                let want = loc.identifier(.bcp47).lowercased()
                let lang = loc.language.languageCode?.identifier ?? ""
                func script(_ l: Locale) -> String {
                    let parts = Locale.Language(identifier: l.identifier(.bcp47))
                        .maximalIdentifier.split(separator: "-")
                    return parts.count > 1 ? String(parts[1]) : ""
                }
                let wantScript = script(loc)
                let sameLang: (Locale) -> Bool = { $0.language.languageCode?.identifier == lang }
                let chosen = supported.first { $0.identifier(.bcp47).lowercased() == want }
                    ?? supported.first { sameLang($0) && script($0) == wantScript }
                    ?? supported.first(where: sameLang)
                Self.dlog("probe: want=\(want) script=\(wantScript) supported=\(supported.count) "
                          + "chosen=\(chosen?.identifier(.bcp47) ?? "none")")
                guard let chosen else {
                    self.fallbackToSF()
                    return
                }
                // 离线资产按需下载（已装则请求为 nil）；失败回退 SF。
                let probe = SpeechTranscriber(locale: chosen, transcriptionOptions: [],
                                              reportingOptions: [], attributeOptions: [])
                if let req = try? await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                    Self.dlog("probe: downloading SpeechAnalyzer assets for \(chosen.identifier(.bcp47))…")
                    do { try await req.downloadAndInstall() } catch {
                        Self.dlog("probe: asset download FAILED (\(error)) → SFSpeech fallback")
                        guard generation == self.probeGeneration else { return }
                        self.fallbackToSF()
                        return
                    }
                }
                guard generation == self.probeGeneration else { return }
                self.analyzerLocale = chosen
                self.engineKind = .analyzer26
                Self.dlog("probe: SpeechAnalyzer ready (\(chosen.identifier(.bcp47)))")
            }
        } else {
            fallbackToSF()
        }
    }

    private func fallbackToSF() {
        let loc = preferredLocale()
        guard let rec = SFSpeechRecognizer(locale: loc), rec.supportsOnDeviceRecognition else {
            engineKind = .unavailable
            Self.dlog("fallback: 本机无 \(loc.identifier) 设备端识别,传感器闲置(云端永不启用)")
            return
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            engineKind = .sfLegacy
            Self.dlog("fallback: SFSpeech on-device ready (\(loc.identifier))")
        case .notDetermined:
            let generation = probeGeneration
            SFSpeechRecognizer.requestAuthorization { status in
                Task { @MainActor in
                    guard generation == self.probeGeneration else { return }
                    self.engineKind = (status == .authorized) ? .sfLegacy : .unavailable
                    Self.dlog("fallback: SFSpeech auth prompt → \(status == .authorized ? "granted" : "denied")")
                }
            }
        default:
            engineKind = .unavailable
            Self.dlog("fallback: 语音识别权限被拒,传感器闲置")
        }
    }

    // MARK: - 工具

    private static func rms(_ samples: [Float]) -> Float {
        var acc: Float = 0
        for s in samples { acc += s * s }
        return (acc / Float(samples.count)).squareRoot()
    }

    static func pcmBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                      channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt,
                                         frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData!.pointee.update(from: src.baseAddress!, count: samples.count)
        }
        return buf
    }
}

// MARK: - 逐段转写引擎（两实现生命周期对称：建段 → feed → finish 拿最终文本）

@MainActor
private protocol SpeechSegmentEngine: AnyObject {
    func feed(_ samples: [Float])
    /// 结束本段并异步返回最终文本（可能为空串）。completion 保证回到主线程。
    func finish(_ completion: @escaping @Sendable (String) -> Void)
    func cancel()
}

/// macOS 26+ SpeechAnalyzer：长语音、离线资产、免「语音识别」授权。
/// 每段新建一套 analyzer/transcriber——与 SF 路径对称，也绕开长会话内部状态漂移。
@available(macOS 26.0, *)
@MainActor
private final class AnalyzerSegmentEngine: SpeechSegmentEngine {
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputBuilder: AsyncStream<AnalyzerInput>.Continuation
    /// finalized 结果**增量**累积(不用 Task 返回值:finalize 卡死时也要拿得到已收部分)。
    private var collected = ""
    private var collectTask: Task<Void, Never>?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var started = false
    /// analyzer.start 是异步的：就绪前到达的样本先攒着（16k f32,60s 段 ≤ ~3.8MB 封顶）。
    private var pending: [[Float]] = []
    private var cancelled = false

    init(locale: Locale) {
        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                  reportingOptions: [], attributeOptions: [])
        transcriber = t
        analyzer = SpeechAnalyzer(modules: [t])
        let (stream, builder) = AsyncStream.makeStream(of: AnalyzerInput.self)
        inputBuilder = builder
        // 结果收集：只取 finalized 结果拼接(volatile 是中间态,会被 final 覆盖)。
        collectTask = Task { @MainActor [weak self] in
            do {
                for try await result in t.results where result.isFinal {
                    self?.collected += String(result.text.characters)
                }
            } catch {
                AudioTranscriber.dlog("analyzer results stream error: \(error)")
            }
        }
        Task { @MainActor [weak self] in
            let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t])
            guard let self, !self.cancelled else { return }
            self.analyzerFormat = fmt
            if let fmt, fmt.sampleRate != 16_000 || fmt.channelCount != 1
                || fmt.commonFormat != .pcmFormatFloat32,
               let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false) {
                self.converter = AVAudioConverter(from: src, to: fmt)
            }
            do {
                try await self.analyzer.start(inputSequence: stream)
            } catch {
                AudioTranscriber.dlog("analyzer start FAILED: \(error)")
            }
            self.started = true
            let queued = self.pending
            self.pending = []
            for s in queued { self.push(s) }
        }
    }

    func feed(_ samples: [Float]) {
        guard !cancelled else { return }
        if !started { pending.append(samples); return }
        push(samples)
    }

    private func push(_ samples: [Float]) {
        guard let src = AudioTranscriber.pcmBuffer(samples) else { return }
        var out = src
        if let conv = converter, let dstFmt = analyzerFormat {
            let cap = AVAudioFrameCount(Double(src.frameLength) * dstFmt.sampleRate
                                        / src.format.sampleRate) + 32
            guard let dst = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: cap) else { return }
            var fedOnce = false
            conv.convert(to: dst, error: nil) { _, status in
                if fedOnce { status.pointee = .noDataNow; return nil }
                fedOnce = true
                status.pointee = .haveData
                return src
            }
            guard dst.frameLength > 0 else { return }
            out = dst
        }
        inputBuilder.yield(AnalyzerInput(buffer: out))
    }

    func finish(_ completion: @escaping @Sendable (String) -> Void) {
        inputBuilder.finish()
        // 强捕获 self:收尾 Task 是本引擎此后的生命线(外层 closeSegment 只保闭包)。
        Task { @MainActor [self] in
            // finalize 与 5s 超时赛跑:分析器卡住(资产/内部态异常)时不丢已收增量。
            let analyzer = self.analyzer
            _ = await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
                group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
                await group.next()
                group.cancelAll()
            }
            try? await Task.sleep(nanoseconds: 200_000_000)   // 给 results 流最后一拍落地
            collectTask?.cancel()
            AudioTranscriber.dlog("analyzer segment finish: \(collected.count)ch")
            completion(collected)
        }
    }

    func cancel() {
        cancelled = true
        inputBuilder.finish()
        collectTask?.cancel()
        let analyzer = self.analyzer
        Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
    }
}

/// 回退路径：SFSpeechRecognizer + 强制设备端识别（macOS < 26，或 locale 无 26 资产）。
/// 每段一个 request（也天然绕开 buffer 识别 ~1 分钟的时长上限）。
@available(macOS 14.4, *)
@MainActor
private final class SFSegmentEngine: SpeechSegmentEngine {
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var latest = ""
    private var finished: ((String) -> Void)?
    private var timeoutWork: DispatchWorkItem?

    init?(locale: Locale) {
        guard let rec = SFSpeechRecognizer(locale: locale), rec.isAvailable,
              rec.supportsOnDeviceRecognition,
              SFSpeechRecognizer.authorizationStatus() == .authorized else { return nil }
        request.requiresOnDeviceRecognition = true   // 云端识别永不启用（A2 红线）
        request.shouldReportPartialResults = true
        task = rec.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let r = result {
                    self.latest = r.bestTranscription.formattedString
                    if r.isFinal { self.complete() }
                }
                if error != nil { self.complete() }
            }
        }
    }

    func feed(_ samples: [Float]) {
        if let buf = AudioTranscriber.pcmBuffer(samples) { request.append(buf) }
    }

    func finish(_ completion: @escaping @Sendable (String) -> Void) {
        finished = completion
        request.endAudio()
        // isFinal 偶发不来（识别器判整段无语音时）：2s 兜底用最新 partial 收尾。
        // 强捕获 self:这条 work item 是收尾期的生命线(外层已弃引用,弱引用会当场释放
        // 引擎、completion 永不执行);complete() 清 finished/timeoutWork 打破临时环。
        let w = DispatchWorkItem {
            Task { @MainActor in self.complete() }
        }
        timeoutWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    func cancel() {
        finished = nil
        timeoutWork?.cancel(); timeoutWork = nil
        task?.cancel(); task = nil
    }

    private func complete() {
        timeoutWork?.cancel(); timeoutWork = nil
        let cb = finished
        finished = nil
        task = nil
        cb?(latest)
    }
}
