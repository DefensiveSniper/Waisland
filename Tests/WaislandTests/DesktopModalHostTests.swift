import AppKit
import SwiftUI
import XCTest
@testable import Waisland

/// 设置、新会话弹窗在盖满主窗口的子窗口里:跟着开关挂上撤下,大小跟着主窗口,只接键盘不当主窗口。
@MainActor
final class DesktopModalHostTests: XCTestCase {
    /// 无边框才不会被系统拉回屏幕可见区;全透明、不接鼠标
    private func makeParent() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
                              styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SnapshotRenderer.hideFromScreen(window)
        window.orderFrontRegardless()
        return window
    }

    func testPanelCoversTheMainWindowAsAChildWhileAModalIsOpen() throws {
        let navigation = DesktopNavigation()
        let host = DesktopModalHost(navigation: navigation) { Color.clear }
        navigation.settings = .general
        XCTAssertNil(host.panel, "主窗口还没建时先不挂")

        let parent = makeParent()
        defer { host.detach(); parent.orderOut(nil) }
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        parent.contentView?.addSubview(field)
        parent.makeFirstResponder(field)
        host.attach(to: parent)

        let panel = try XCTUnwrap(host.panel)
        XCTAssertTrue(panel.parent === parent)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame, parent.frame)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain, "主窗口保持激活外观")
        XCTAssertFalse(panel.hidesOnDeactivate, "切到别的 app 时弹窗不能自己消失")
        XCTAssertTrue(parent.firstResponder === field, "主窗口的焦点原样留着,关掉弹窗就回来")

        parent.setFrame(NSRect(x: -20_000, y: -20_000, width: 1000, height: 700), display: false)
        host.followParentFrame()
        XCTAssertEqual(panel.frame, parent.frame)

        host.detach()
        XCTAssertFalse(panel.isVisible, "主窗口关掉时撤下")
        host.attach(to: parent)
        XCTAssertTrue(panel.isVisible, "主窗口再上屏时弹窗还开着就挂回来")
    }

    func testClosingFadesOutThenDetachesUnlessReopened() throws {
        let navigation = DesktopNavigation()
        let host = DesktopModalHost(navigation: navigation) { Color.clear }
        let parent = makeParent()
        defer { host.detach(); parent.orderOut(nil) }
        host.attach(to: parent)
        let panel = try XCTUnwrap(host.panel)
        XCTAssertFalse(panel.isVisible, "没打开弹窗时不上屏")

        navigation.settings = .jobs
        XCTAssertTrue(panel.isVisible)
        navigation.settings = nil
        XCTAssertTrue(panel.ignoresMouseEvents, "淡出期间点击落到主窗口")
        navigation.settings = .general
        XCTAssertFalse(panel.ignoresMouseEvents)
        RunLoop.current.run(until: Date().addingTimeInterval(DesktopModalHost.fadeOut + 0.15))
        XCTAssertTrue(panel.isVisible, "淡出途中又打开,不撤")

        navigation.settings = nil
        RunLoop.current.run(until: Date().addingTimeInterval(DesktopModalHost.fadeOut + 0.15))
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(panel.parent)
    }

    /// 设置里的确认框、详情 sheet 挂在弹窗窗口上
    func testModalWindowCanHostSheets() {
        let panel = DesktopModalPanel(content: NSView())
        panel.setFrame(NSRect(x: -20_000, y: -20_000, width: 800, height: 600), display: false)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                             styleMask: [.titled], backing: .buffered, defer: true)
        panel.beginSheet(sheet)
        XCTAssertTrue(panel.attachedSheet === sheet)
        panel.endSheet(sheet)
    }
}
