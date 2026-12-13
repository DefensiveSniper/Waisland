import CoreGraphics
import Foundation
import ApplicationServices

// 实验:wai 风格的合成按键(CombinedSessionState 源 + postToPid)是否污染
// HIDSystemState 的"距上次硬件 keyDown"计时器?
// CLEAN → Rust 可直接用 CGEventSourceSecondsSinceLastEventType 做键盘让位信号(零 IPC)。
// POLLUTED → 必须改走岛侧 listen-only tap。

let trusted = AXIsProcessTrusted()
print("AXIsProcessTrusted=\(trusted)")

func hidKey() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) }
func combKey() -> Double { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) }

let hidBefore = hidKey()
let combBefore = combKey()
print(String(format: "before: hid=%.3f comb=%.3f", hidBefore, combBefore))

// 目标 pid:一个无 GUI 的 sleep 进程,事件投过去无任何可见副作用。
let p = Process()
p.executableURL = URL(fileURLWithPath: "/bin/sleep")
p.arguments = ["3"]
try! p.run()

let src = CGEventSource(stateID: .combinedSessionState)
guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
    print("FAILED to create events"); exit(1)
}
down.postToPid(p.processIdentifier)
up.postToPid(p.processIdentifier)
Thread.sleep(forTimeInterval: 0.15)

let hidAfter = hidKey()
let combAfter = combKey()
print(String(format: "after:  hid=%.3f comb=%.3f", hidAfter, combAfter))

// 判读:post 后 HID 计时若被重置(≈0.15s)→ 污染;继续单调增长 → 干净。
// comb 计时重置可证明 post 确实生效了(排除"没权限静默丢弃"的假阴性)。
let postRegistered = combAfter < 0.5
let hidReset = hidAfter < 0.5
print("post registered (comb reset): \(postRegistered)")
print("verdict: \(hidReset ? "POLLUTED — HID counter reset by synthetic key" : (postRegistered ? "CLEAN — synthetic key touched combined but NOT hid" : "INCONCLUSIVE — post may have been dropped (no AX trust?)"))")
