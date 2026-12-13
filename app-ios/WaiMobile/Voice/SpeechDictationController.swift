import AVFAudio
import Foundation
import Observation
import Speech

/// 原生 iOS 语音听写控制器，用于对话页随时语音插话或派活。
@MainActor
@Observable
final class SpeechDictationController {
    private(set) var isListening = false
    private(set) var errorMessage: String?

    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var prefixText = ""
    private var onUpdateText: ((String) -> Void)?

    func toggle(currentText: String, onUpdate: @escaping (String) -> Void) {
        if isListening {
            stop()
        } else {
            Task { await start(prefix: currentText, onUpdate: onUpdate) }
        }
    }

    func stop() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func start(prefix: String, onUpdate: @escaping (String) -> Void) async {
        errorMessage = nil
        let speechAllowed = await requestSpeechPermission()
        guard speechAllowed else {
            errorMessage = "请在系统设置中允许语音识别权限"
            return
        }
        let micAllowed = await AVAudioApplication.requestRecordPermission()
        guard micAllowed else {
            errorMessage = "请在系统设置中允许麦克风权限"
            return
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "当前设备语音识别暂不可用"
            return
        }

        stop()
        prefixText = prefix
        onUpdateText = onUpdate

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            // 仅捕获局部 request，避免在实时音频线程访问 MainActor 状态。
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }

            audioEngine.prepare()
            try audioEngine.start()
            isListening = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let transcript = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let hasError = error != nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let transcript, !transcript.isEmpty {
                        let sep = self.prefixText.isEmpty ? "" : " "
                        self.onUpdateText?(self.prefixText + sep + transcript)
                    }
                    if hasError || isFinal {
                        self.stop()
                    }
                }
            }
        } catch {
            stop()
            errorMessage = "无法启动语音听写：\(error.localizedDescription)"
        }
    }

    private func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }
}
