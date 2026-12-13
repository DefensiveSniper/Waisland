import Cocoa
import ApplicationServices
// probe2 <name> [ATTR|ROLE ...] — 只从 AXWindows 往下数(绝不读 app 元素的 AXRole,Electron/Chrome 读它会自开 kAXModeBasic)
// ROLE = 读一次 app 元素 AXRole 作为唤醒手段;其余参数当布尔属性设 true
func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
func count(_ e: AXUIElement, _ d: Int, _ roles: inout [String:Int], _ budget: inout Int) -> Int {
  if d > 60 || budget <= 0 { return 0 }; budget -= 1
  roles[(attr(e, "AXRole") as? String) ?? "?", default: 0] += 1
  var n = 1
  for k in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { n += count(k, d+1, &roles, &budget) }
  return n }
let args = CommandLine.arguments
guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == args[1] }) else { print("not running"); exit(0) }
let ax = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(ax, 3)
func report(_ tag: String) {
  var roles = [String:Int](); var budget = 20000; var n = 0
  let wins = (attr(ax, "AXWindows") as? [AXUIElement]) ?? []
  for w in wins { n += count(w, 0, &roles, &budget) }
  let key = ["AXButton","AXLink","AXTextField","AXCheckBox","AXWebArea"].map { "\($0)=\(roles[$0] ?? 0)" }.joined(separator: " ")
  print("[\(tag)] windows=\(wins.count) nodes=\(n) \(key)")
}
report("before")
for a in args.dropFirst(2) {
  if a == "ROLE" { print("read app AXRole =", (attr(ax, "AXRole") as? String) ?? "nil"); continue }
  let err = AXUIElementSetAttributeValue(ax, a as CFString, kCFBooleanTrue); print("set \(a): err=\(err.rawValue)")
}
if args.count > 2 { Thread.sleep(forTimeInterval: 2.0); report("after+2s") }
