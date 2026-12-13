import AVFoundation
import Foundation
import Observation
import WatchKit

/// Apple Watch 原生麦克风短录音器：采集 16kHz 单声道 AAC（.m4a），提供实时声波电平与 45 秒上限。
@MainActor
@Observable
final class WatchVoiceRecorder {
    private(set) var isRecording = false
    private(set) var elapsedSeconds: Int = 0
    private(set) var levels: [CGFloat] = [0.22, 0.35, 0.50, 0.35, 0.22]
    private(set) var errorMessage: String?

    var onAutoStop: ((Data, Int) -> Void)?

    private static let maxDurationSeconds: TimeInterval = 45

    private var recorder: AVAudioRecorder?
    private var fileURL: URL?
    private var startedAt: Date?
    private var meterTask: Task<Void, Never>?

    func start() async {
        guard !isRecording else { return }
        errorMessage = nil

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            errorMessage = "请在手表设置中允许 WAI 使用麦克风"
            WKInterfaceDevice.current().play(.failure)
            return
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-watch-voice-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            AVEncoderBitRateKey: 24_000,
        ]

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [])
            try session.setActive(true)

            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.isMeteringEnabled = true
            guard rec.prepareToRecord(), rec.record() else {
                cleanupSessionAndFile(url)
                errorMessage = "无法启动麦克风录音"
                WKInterfaceDevice.current().play(.failure)
                return
            }

            recorder = rec
            fileURL = url
            startedAt = Date()
            elapsedSeconds = 0
            isRecording = true
            WKInterfaceDevice.current().play(.start)
            startMeterLoop()
        } catch {
            cleanupSessionAndFile(url)
            errorMessage = "麦克风启动失败"
            WKInterfaceDevice.current().play(.failure)
        }
    }

    func cancel() {
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        if let url = fileURL {
            cleanupSessionAndFile(url)
        } else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        fileURL = nil
        startedAt = nil
        isRecording = false
        elapsedSeconds = 0
        WKInterfaceDevice.current().play(.directionDown)
    }

    func finish() -> (data: Data, durationMs: Int)? {
        guard isRecording else { return nil }
        meterTask?.cancel()
        meterTask = nil

        let durationMs = Int(max(0, Date().timeIntervalSince(startedAt ?? Date())) * 1000)
        recorder?.stop()
        recorder = nil
        isRecording = false
        startedAt = nil
        elapsedSeconds = 0

        let url = fileURL
        fileURL = nil
        defer {
            if let url { cleanupSessionAndFile(url) }
        }

        guard durationMs >= 300, let url, let data = try? Data(contentsOf: url), !data.isEmpty else {
            errorMessage = "录音太短，请再试一次"
            WKInterfaceDevice.current().play(.failure)
            return nil
        }
        WKInterfaceDevice.current().play(.success)
        return (data, durationMs)
    }

    func clearError() {
        errorMessage = nil
    }

    private func startMeterLoop() {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard let self, !Task.isCancelled, self.isRecording, let rec = self.recorder else { return }
                let elapsed = Date().timeIntervalSince(self.startedAt ?? Date())
                self.elapsedSeconds = Int(elapsed)
                if elapsed >= Self.maxDurationSeconds {
                    if let payload = self.finish() {
                        self.onAutoStop?(payload.data, payload.durationMs)
                    }
                    return
                }
                rec.updateMeters()
                let db = rec.averagePower(forChannel: 0)
                let normalized = CGFloat(max(0.16, min(1.0, (db + 52) / 44)))
                self.levels = Array(self.levels.dropFirst()) + [normalized]
            }
        }
    }

    private func cleanupSessionAndFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
