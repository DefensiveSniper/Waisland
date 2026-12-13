import AVFoundation
import Speech

/// On-device voice loop for the island: microphone → speech-to-text (Speech
/// framework) → 输入框。语音只做输入法：识别结果实时上屏，由人决定是否发送。
///
/// Fully local — no realtime/WebRTC endpoint needed, works with any text-only
/// provider gateway (whatever the settings point at). Requires NSMicrophoneUsageDescription +
/// NSSpeechRecognitionUsageDescription in Info.plist (TCC prompts on first use).
@MainActor
final class VoiceController: ObservableObject {
    enum State: Equatable { case idle, listening }

    @Published private(set) var state: State = .idle
    @Published private(set) var partialTranscript: String = ""
    @Published private(set) var authorized = false

    /// Delivered when a listening session ends with non-empty text.
    var onTranscript: ((String) -> Void)?
    /// 每次识别出新的中间结果时回调，供调用方把文字实时写进输入框（与打字同形）。
    var onPartial: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    /// 会话代数:每次开始监听自增。识别回调与 stop 的 700ms 兜底都持有当时的代数,
    /// 执行前比对 —— 否则旧会话的迟到回调/兜底会把**新**会话当旧会话终结:拆掉新
    /// 会话的 tap,并用旧 snapshot 再次触发 onTranscript(旧话被重复提交跑一轮 turn)。
    private var generation = 0

    // MARK: - Authorization

    func requestAuthorization() async {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        authorized = speech && mic
    }

    // MARK: - Listening (STT)

    func toggle() {
        state == .listening ? stopListening() : startListening()
    }

    func startListening() {
        guard state != .listening,
              let recognizer, recognizer.isAvailable else { return }

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        // 无输入设备(无麦机型、聚合设备损坏)时格式为 0Hz/0ch,installTap/engine.start
        // 会抛 ObjC 异常 —— Swift 的 do/catch 接不住,直接崩 app;先验格式,无效即放弃。
        guard format.sampleRate > 0, format.channelCount > 0 else { return }

        generation += 1
        let gen = generation

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)         // append from the audio thread (Apple's pattern)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            cleanupAudio()
            state = .idle
            return
        }

        partialTranscript = ""
        state = .listening
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                // 代数校验:本会话已被取消/收尾后,识别器的迟到回调不得再改写新会话的状态。
                guard let self, gen == self.generation else { return }
                if let result {
                    self.partialTranscript = result.bestTranscription.formattedString
                    self.onPartial?(self.partialTranscript)
                    if result.isFinal { self.finish(with: self.partialTranscript) }
                }
                if error != nil { self.finish(with: self.partialTranscript) }
            }
        }
    }

    func stopListening() {
        guard state == .listening else { return }
        request?.endAudio()                        // flush → recognizer returns isFinal
        // Fallback: if the final result doesn't arrive promptly, finalize the partial.
        let snapshot = partialTranscript
        let gen = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            // 代数校验:0.7s 内本会话正常收尾、用户又开了新会话时,这个陈旧兜底必须失效——
            // 否则它会拆掉新会话的音频链,并把旧 snapshot 重复提交跑一整轮 agent turn。
            if self.state == .listening, gen == self.generation { self.finish(with: snapshot) }
        }
    }

    private func finish(with text: String) {
        guard state == .listening else { return }
        cleanupAudio()
        state = .idle
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { onTranscript?(trimmed) }
    }

    private func cleanupAudio() {
        task?.cancel(); task = nil
        request = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
    }
}
