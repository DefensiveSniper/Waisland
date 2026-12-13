import Cocoa
import FlutterMacOS

// 覆盖 flutter create 模板的 AppDelegate:FlutterAppDelegate 在 applicationWillFinishLaunching
// 里把窗口标题改成 CFBundleName,这里在启动完成后钉回夹具统一标题。
@main
class AppDelegate: FlutterAppDelegate {
  override func applicationDidFinishLaunching(_ notification: Notification) {
    mainFlutterWindow?.title = "WAI Wake Fixture"
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
