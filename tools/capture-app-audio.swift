// Core Audio process-tap recorder (macOS 14.4+): taps a target app's audio output
// WITHOUT any loopback driver, writes a 16-bit WAV. Used to capture Vibe Island's
// actual builtin8bit event sounds for faithful reverse-engineering.
//
// Build: swiftc capture.swift -o capture -framework CoreAudio -framework AudioToolbox -framework Foundation
// Run:   ./capture <seconds> <out.wav> [pid]      (pid defaults to the vibe-island process)
import Foundation
import CoreAudio
import AudioToolbox

func die(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }
func check(_ st: OSStatus, _ what: String) { if st != noErr { die("ERR \(what): OSStatus \(st)") } }

// --- args ---
let args = CommandLine.arguments
let seconds = args.count > 1 ? Double(args[1]) ?? 20 : 20
let outPath = args.count > 2 ? args[2] : "capture.wav"
var pid: pid_t = args.count > 3 ? pid_t(args[3]) ?? 0 : 0
if pid == 0 {
    // find vibe-island pid
    let p = Process(); p.launchPath = "/usr/bin/pgrep"; p.arguments = ["-x", "vibe-island"]
    let pipe = Pipe(); p.standardOutput = pipe; try? p.run(); p.waitUntilExit()
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    pid = pid_t(String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first.map(String.init) ?? "0") ?? 0
}
if pid == 0 { die("no target pid (vibe-island not running?)") }
FileHandle.standardError.write("target pid=\(pid), recording \(seconds)s -> \(outPath)\n".data(using: .utf8)!)

// --- PID -> AudioObjectID ---
func translatePID(_ pid: pid_t) -> AudioObjectID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var procPID = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = withUnsafeMutablePointer(to: &procPID) { qual in
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                   UInt32(MemoryLayout<pid_t>.size), qual, &size, &obj)
    }
    check(st, "translatePID"); return obj
}
let procObj = translatePID(pid)

// --- create process tap (mono mixdown of the one process) ---
let tapDesc = CATapDescription(monoMixdownOfProcesses: [procObj])
tapDesc.isPrivate = true
tapDesc.muteBehavior = .unmuted
var tapID = AudioObjectID(kAudioObjectUnknown)
check(AudioHardwareCreateProcessTap(tapDesc, &tapID), "createProcessTap")

// tap UID
func tapUID(_ tap: AudioObjectID) -> CFString {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var uid: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    check(withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, $0) }, "tapUID")
    return uid
}
let uid = tapUID(tapID)

// tap stream format
func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    check(AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &asbd), "tapFormat")
    return asbd
}
let fmt = tapFormat(tapID)
let sampleRate = fmt.mSampleRate > 0 ? fmt.mSampleRate : 48000
FileHandle.standardError.write("tap format: \(sampleRate)Hz ch=\(fmt.mChannelsPerFrame) flags=\(fmt.mFormatFlags)\n".data(using: .utf8)!)

// --- aggregate device wrapping the tap ---
let aggUID = UUID().uuidString
let aggDict: [String: Any] = [
    kAudioAggregateDeviceNameKey as String: "wai-capture",
    kAudioAggregateDeviceUIDKey as String: aggUID,
    kAudioAggregateDeviceIsPrivateKey as String: 1,
    kAudioAggregateDeviceIsStackedKey as String: 0,
    kAudioAggregateDeviceTapAutoStartKey as String: 1,
    kAudioAggregateDeviceTapListKey as String: [[
        kAudioSubTapUIDKey as String: uid,
        kAudioSubTapDriftCompensationKey as String: 0,
    ]],
]
var aggID = AudioObjectID(kAudioObjectUnknown)
check(AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID), "createAggregate")

// --- capture buffer ---
var samples = [Float]()
samples.reserveCapacity(Int(sampleRate * seconds) + 4096)
let lock = NSLock()

var ioProc: AudioDeviceIOProcID?
let st = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggID, nil) { (_, inData, _, _, _) in
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
    guard let buf = abl.first, let mData = buf.mData else { return }
    let n = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
    let ptr = mData.assumingMemoryBound(to: Float.self)
    lock.lock()
    for i in 0..<n { samples.append(ptr[i]) }   // channel 0 (mono mixdown)
    lock.unlock()
}
check(st, "createIOProc")
check(AudioDeviceStart(aggID, ioProc), "deviceStart")
FileHandle.standardError.write("recording... trigger the sound(s) in Vibe Island now\n".data(using: .utf8)!)

Thread.sleep(forTimeInterval: seconds)

AudioDeviceStop(aggID, ioProc)
if let ip = ioProc { AudioDeviceDestroyIOProcID(aggID, ip) }
AudioHardwareDestroyAggregateDevice(aggID)
AudioHardwareDestroyProcessTap(tapID)

// --- write 16-bit mono WAV ---
lock.lock(); let out = samples; lock.unlock()
let sr = UInt32(sampleRate)
var data = Data()
func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
let dataBytes = out.count * 2
data.append("RIFF".data(using: .ascii)!); data.append(le32(UInt32(36 + dataBytes))); data.append("WAVE".data(using: .ascii)!)
data.append("fmt ".data(using: .ascii)!); data.append(le32(16)); data.append(le16(1)); data.append(le16(1))
data.append(le32(sr)); data.append(le32(sr * 2)); data.append(le16(2)); data.append(le16(16))
data.append("data".data(using: .ascii)!); data.append(le32(UInt32(dataBytes)))
for s in out { let v = Int16(max(-1, min(1, s)) * 32767); data.append(le16(UInt16(bitPattern: v))) }
try! data.write(to: URL(fileURLWithPath: outPath))
let peak = out.map { abs($0) }.max() ?? 0
FileHandle.standardError.write("wrote \(out.count) samples (\(String(format: "%.2f", Double(out.count)/sampleRate))s) peak=\(String(format: "%.3f", peak)) -> \(outPath)\n".data(using: .utf8)!)
