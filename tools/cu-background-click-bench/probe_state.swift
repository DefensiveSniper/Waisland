// 读前台 app、真实光标位置与硬件鼠标计数;`front <pid>` 先把该 app 设为前台。
import AppKit

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "front",
   let pid = Int32(CommandLine.arguments[2]) {
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
}
// frontmostApplication 是推送式属性,不泵 runloop 读到的是陈旧值。
RunLoop.current.run(until: Date().addingTimeInterval(0.2))
let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
let location = CGEvent(source: nil)!.location
let moves = CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved)
let clicks = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
print("{\"front\":\(front),\"x\":\(location.x),\"y\":\(location.y),\"moves\":\(moves),\"clicks\":\(clicks)}")
