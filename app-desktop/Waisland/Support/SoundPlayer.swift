import AVFoundation
import AppKit

/// Plays WAI's 8-bit status effects (app-desktop/Resources/Sounds/*.wav) through an
/// AVAudioEngine → AVAudioUnitTimePitch graph, so the 声音 → 音调 slider shifts
/// pitch (±12 semitones) without changing the effects' length. Gated by the 声音
/// settings: master switch, volume, per-event toggles. `preview` ignores the
/// per-event gate so the settings page can audition a sound that's switched off.
@MainActor
final class SoundPlayer {
    static let shared = SoundPlayer()

    enum Effect: String, CaseIterable {
        case submit, done, error, approval, summon

        /// The per-event UserDefaults toggle, if the user can disable it.
        var toggleKey: String? {
            switch self {
            case .submit: return SettingsKeys.soundSubmit
            case .done:   return SettingsKeys.soundDone
            case .error:  return SettingsKeys.soundError
            case .approval: return nil            // 无独立开关,仅随总开关
            case .summon:   return SettingsKeys.soundSummon  // ⌥Space 唤起音:声音▸提示音可单独关
            }
        }
    }

    static let pitchRange: ClosedRange<Int> = -12...12   // semitones

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pitchUnit = AVAudioUnitTimePitch()
    private var buffers: [Effect: AVAudioPCMBuffer] = [:]
    /// 当前音频图连线所用的格式(nil = 尚未连线)。
    private var graphFormat: AVAudioFormat?
    /// 空闲停机任务:音效播完约 2s 后停引擎,新的播放会取消它。
    private var idleStopTask: Task<Void, Never>?
    private let defaults = UserDefaults.standard

    private init() {}

    private var masterEnabled: Bool { defaults.bool(forKey: SettingsKeys.soundEnabled) }
    private var volume: Float { Float(defaults.double(forKey: SettingsKeys.soundVolume)) }
    private var pitchCents: Float {
        let semis = min(Self.pitchRange.upperBound, max(Self.pitchRange.lowerBound,
                                                        defaults.integer(forKey: SettingsKeys.soundPitch)))
        return Float(semis) * 100   // AVAudioUnitTimePitch.pitch is in cents
    }

    /// 同类音效的最近播放时刻——多会话同刻同类事件（两个会话几乎同时完成）只响一声。
    private var lastPlayedAt: [Effect: Date] = [:]

    /// Play an effect for a real WAI event — respects every gate.
    func play(_ effect: Effect) {
        guard masterEnabled else { return }
        if let key = effect.toggleKey, !defaults.bool(forKey: key) { return }
        let now = Date()
        if let last = lastPlayedAt[effect], now.timeIntervalSince(last) < 0.05 { return }
        lastPlayedAt[effect] = now
        emit(effect)
    }

    /// Audition an effect from the settings page — only respects volume + pitch.
    func preview(_ effect: Effect) { emit(effect) }

    private func emit(_ effect: Effect) {
        guard let buffer = buffer(for: effect) else { return }
        setupGraph(format: buffer.format)
        pitchUnit.pitch = pitchCents
        engine.mainMixerNode.outputVolume = max(0, min(1, volume))
        idleStopTask?.cancel(); idleStopTask = nil
        if !engine.isRunning { try? engine.start() }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts) { [weak self] in
            // 回调在音频渲染线程 → 回主线程安排空闲停机。
            Task { @MainActor in self?.scheduleIdleStop() }
        }
        if !player.isPlaying { player.play() }
    }

    /// 音效播完 ~2s 后停引擎:不停的话 CoreAudio IOProc 以 ~10ms 周期常醒渲染静音,
    /// 对 7×24 常驻进程是持续的空转能耗。下一次 emit 由 engine.start 兜底重启。
    private func scheduleIdleStop() {
        idleStopTask?.cancel()
        idleStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.player.stop()
            self.engine.stop()
        }
    }

    private func setupGraph(format: AVAudioFormat) {
        if let current = graphFormat, current == format { return }
        // 首次连线,或素材格式与已连格式不一致时重连:scheduleBuffer 要求 buffer 与节点
        // 连接格式一致,不一致会抛 NSException 直接崩 —— 哪天 gen-sounds.py 换采样率
        // 重生成任一 wav,首个播放的格式就不再能锁死全图。
        if graphFormat != nil {
            engine.stop()
            engine.disconnectNodeOutput(player)
            engine.disconnectNodeOutput(pitchUnit)
        } else {
            engine.attach(player)
            engine.attach(pitchUnit)
        }
        engine.connect(player, to: pitchUnit, format: format)
        engine.connect(pitchUnit, to: engine.mainMixerNode, format: format)
        engine.prepare()
        graphFormat = format
    }

    private func buffer(for effect: Effect) -> AVAudioPCMBuffer? {
        if let cached = buffers[effect] { return cached }
        guard let url = url(for: effect),
              let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return nil }
        buffers[effect] = buffer
        return buffer
    }

    /// Bundled (Contents/Resources/Sounds) first; fall back to the repo path for
    /// `swift run`/unbundled dev runs — mirrors how the agent binary is resolved.
    private func url(for effect: Effect) -> URL? {
        if let u = Bundle.main.url(forResource: effect.rawValue, withExtension: "wav", subdirectory: "Sounds") {
            return u
        }
        let dev = URL(fileURLWithPath: AppPaths.devRoot)
            .appendingPathComponent("app-desktop/Resources/Sounds/\(effect.rawValue).wav")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }
}
