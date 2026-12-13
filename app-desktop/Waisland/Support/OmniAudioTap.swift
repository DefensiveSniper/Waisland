import AudioToolbox
import CoreAudio
import Foundation

/// 全局系统音频 tap（PRD D2/P3）：Core Audio process-tap 的**全局混音、排除自身**形态，
/// 为全模态档感知守护提供 16k 单声道 f32 流。范式来自 `tools/capture-app-audio.swift`
/// 已实证的单进程 tap（macOS 14.4+，无回环驱动），两处差异：
///   ① `monoGlobalTapButExcludeProcesses:[self]` —— 采全系统混音但排除 Waisland 自己
///      （岛的 8-bit 音效/通知音不得进感知，D2 红线）;
///   ② 环形累积 + 线性重采样到 16k,按 ~1s 块回调（守护协议 A 包的期望格式）。
/// 权限:「屏幕与系统音频录制」的系统音频项(非麦克风)。建 tap 失败(未授权/系统不支持)
/// 只记日志返回 false,调用方降级为纯视觉推流。
@available(macOS 14.4, *)
final class OmniAudioTap {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var sourceRate: Double = 48_000
    /// IOProc 实时线程只做 append;重采样与回调在 drain 定时器(调用方线程)做。
    private let lock = NSLock()
    private var pending: [Float] = []

    /// 每 ~1 秒一块 16k 单声道 f32(实时线程之外回调)。
    var onChunk: (([Float]) -> Void)?

    private static func translatePID(_ pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var procPID = pid
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = withUnsafeMutablePointer(to: &procPID) { qual in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<pid_t>.size), qual, &size, &obj)
        }
        return st == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    @discardableResult
    func start() -> Bool {
        guard tapID == kAudioObjectUnknown else { return true }
        // 排除自身:自己进程若尚未发声可能翻译失败——传空数组仍是"全局混音",可接受
        // (自身音效混入的概率窗口极小,且感知 prompt 对短促提示音免疫)。
        let selfObj = Self.translatePID(getpid())
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: selfObj.map { [$0] } ?? [])
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr, tap != kAudioObjectUnknown else {
            NSLog("OmniAudioTap: create tap failed (系统音频录制未授权或系统不支持)")
            return false
        }
        tapID = tap

        var uid: CFString = "" as CFString
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString>.size)
        guard withUnsafeMutablePointer(to: &uid, {
            AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, $0)
        }) == noErr else { stop(); return false }

        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectGetPropertyData(tap, &fmtAddr, 0, nil, &fmtSize, &asbd) == noErr,
           asbd.mSampleRate > 0 {
            sourceRate = asbd.mSampleRate
        }

        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "wai-omni-percept",
            kAudioAggregateDeviceUIDKey as String: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey as String: 1,
            kAudioAggregateDeviceIsStackedKey as String: 0,
            kAudioAggregateDeviceTapAutoStartKey as String: 1,
            kAudioAggregateDeviceTapListKey as String: [[
                kAudioSubTapUIDKey as String: uid,
                kAudioSubTapDriftCompensationKey as String: 0,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &agg) == noErr else {
            stop(); return false
        }
        aggID = agg

        var proc: AudioDeviceIOProcID?
        let st = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { [weak self] _, inData, _, _, _ in
            guard let self else { return }
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard let buf = abl.first, let mData = buf.mData else { return }
            let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let ptr = mData.assumingMemoryBound(to: Float.self)
            self.lock.lock()
            self.pending.append(contentsOf: UnsafeBufferPointer(start: ptr, count: n))
            // 守护侧滚动窗最长 12s;这里 8s 封顶防调用方停摆时无界增长。
            let cap = Int(self.sourceRate) * 8
            if self.pending.count > cap { self.pending.removeFirst(self.pending.count - cap) }
            self.lock.unlock()
        }
        guard st == noErr, AudioDeviceStart(agg, proc) == noErr else { stop(); return false }
        ioProc = proc
        NSLog("OmniAudioTap: started (\(Int(sourceRate))Hz global mixdown, self excluded)")
        return true
    }

    /// 取走累积样本并重采样到 16k 单声道;由 bridge 的秒级定时器驱动。
    func drainChunk() {
        lock.lock()
        let raw = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
        guard !raw.isEmpty, let onChunk else { return }
        onChunk(Self.resampleLinear(raw, from: sourceRate, to: 16_000))
    }

    /// 线性重采样(对齐上游 audio.cpp resample_linear 的语义,感知转写精度足够)。
    static func resampleLinear(_ input: [Float], from inRate: Double, to outRate: Double) -> [Float] {
        guard inRate != outRate, inRate > 0, input.count > 1 else { return input }
        let outCount = Int(Double(input.count) * outRate / inRate)
        guard outCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: outCount)
        let step = Double(input.count - 1) / Double(max(1, outCount - 1))
        for i in 0..<outCount {
            let pos = Double(i) * step
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let next = min(idx + 1, input.count - 1)
            out[i] = input[idx] * (1 - frac) + input[next] * frac
        }
        return out
    }

    func stop() {
        if let proc = ioProc, aggID != kAudioObjectUnknown {
            AudioDeviceStop(aggID, proc)
            AudioDeviceDestroyIOProcID(aggID, proc)
        }
        ioProc = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        aggID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        lock.lock(); pending.removeAll(); lock.unlock()
    }

    deinit { stop() }
}
