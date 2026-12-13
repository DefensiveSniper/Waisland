@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// 移动端加密语音短消息的本机离线转写器：优先 macOS 26 SpeechAnalyzer，不可用时回退设备端 SFSpeechRecognizer。
enum MobileVoiceTranscriber {
    private static let maxAudioBytes = 2 * 1024 * 1024

    static func transcribe(audioData: Data, format: String) async -> String? {
        guard !audioData.isEmpty, audioData.count <= maxAudioBytes else { return nil }
        let ext = sanitizedExtension(format)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-mobile-voice-\(UUID().uuidString).\(ext)")
        do {
            try audioData.write(to: tempURL, options: .atomic)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if #available(macOS 26.0, *) {
            if let text = await transcribeWithAnalyzer(url: tempURL), !text.isEmpty {
                return text
            }
        }
        return await transcribeWithSFSpeech(url: tempURL)
    }

    @available(macOS 26.0, *)
    private static func transcribeWithAnalyzer(url: URL) async -> String? {
        guard let locale = await resolveAnalyzerLocale(preferred: Locale(identifier: "zh-CN")) else {
            return nil
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        if let req = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            do {
                try await req.downloadAndInstall()
            } catch {
                return nil
            }
        }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collectTask = Task<String, Never> {
            var parts: [String] = []
            do {
                for try await result in transcriber.results where result.isFinal {
                    parts.append(String(result.text.characters))
                }
            } catch {}
            return parts.joined()
        }

        _ = await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await analyzer.analyzeSequence(from: file)
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
            await group.next()
            group.cancelAll()
        }

        try? await Task.sleep(nanoseconds: 150_000_000)
        collectTask.cancel()
        let raw = await collectTask.value
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @available(macOS 26.0, *)
    private static func resolveAnalyzerLocale(preferred: Locale) async -> Locale? {
        let supported = await SpeechTranscriber.supportedLocales
        let want = preferred.identifier(.bcp47).lowercased()
        let lang = preferred.language.languageCode?.identifier ?? ""
        func script(_ l: Locale) -> String {
            let parts = Locale.Language(identifier: l.identifier(.bcp47))
                .maximalIdentifier.split(separator: "-")
            return parts.count > 1 ? String(parts[1]) : ""
        }
        let wantScript = script(preferred)
        let sameLang: (Locale) -> Bool = { $0.language.languageCode?.identifier == lang }
        // 按精确 BCP-47 → 同语种同文字（防止简体落到繁粤）→ 同语种兜底匹配。
        return supported.first { $0.identifier(.bcp47).lowercased() == want }
            ?? supported.first { sameLang($0) && script($0) == wantScript }
            ?? supported.first(where: sameLang)
    }

    private static func transcribeWithSFSpeech(url: URL) async -> String? {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            let granted = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
            }
            guard granted else { return nil }
        } else if status != .authorized {
            return nil
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.isAvailable
        else { return nil }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition

        return await withCheckedContinuation { cont in
            let box = ResumeOnceBox(continuation: cont)
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    box.resume(with: text.isEmpty ? nil : text)
                } else if error != nil {
                    box.resume(with: nil)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                task.cancel()
                box.resume(with: nil)
            }
        }
    }

    private static func sanitizedExtension(_ format: String) -> String {
        let clean = format.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        switch clean {
        case "m4a", "wav", "caf", "aac", "mp4": return clean
        default: return "m4a"
        }
    }
}

private final class ResumeOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?

    init(continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(with value: String?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}
