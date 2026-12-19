import AppKit
import XCTest
@testable import Waisland

@MainActor
final class WaiTooltipTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)

    func testLayoutCentersBelowAnchorByDefault() {
        let anchor = NSRect(x: 500, y: 400, width: 30, height: 30)
        let size = CGSize(width: 90, height: 26)
        let frame = WaiTooltipLayout.frame(contentSize: size, anchor: anchor, visibleScreen: screen)
        XCTAssertEqual(frame.origin.x, 470)
        XCTAssertEqual(frame.origin.y, 400 - 26 - WaiTooltipLayout.gap)
        XCTAssertEqual(frame.size, size)
    }

    func testLayoutFlipsAboveWhenNearBottomEdge() {
        let anchor = NSRect(x: 500, y: 12, width: 30, height: 30)
        let size = CGSize(width: 90, height: 26)
        let frame = WaiTooltipLayout.frame(contentSize: size, anchor: anchor, visibleScreen: screen)
        XCTAssertEqual(frame.origin.y, anchor.maxY + WaiTooltipLayout.gap)
    }

    func testLayoutClampsToHorizontalEdges() {
        let size = CGSize(width: 140, height: 26)
        let leftAnchor = NSRect(x: 4, y: 400, width: 20, height: 20)
        let leftFrame = WaiTooltipLayout.frame(contentSize: size, anchor: leftAnchor, visibleScreen: screen)
        XCTAssertEqual(leftFrame.minX, WaiTooltipLayout.edgeInset)

        let rightAnchor = NSRect(x: 1410, y: 400, width: 20, height: 20)
        let rightFrame = WaiTooltipLayout.frame(contentSize: size, anchor: rightAnchor, visibleScreen: screen)
        XCTAssertEqual(rightFrame.maxX, screen.maxX - WaiTooltipLayout.edgeInset)
    }

    func testPanelMeasureWrapsLongTextWithinMaxWidth() {
        let panel = WaiTooltipPanel()
        let shortSize = panel.measure(text: "在访达中显示")
        let longSize = panel.measure(text: "推理强度（reasoning effort）决定思考有多深；default 用模型自己的默认深度，也可以按需要手动切换。")
        XCTAssertLessThan(shortSize.width, 160)
        XCTAssertLessThanOrEqual(longSize.width, 320)
        XCTAssertGreaterThan(longSize.height, shortSize.height)
    }

    func testSingleLineTooltipHorizontallyCentersTextSymmetrically() throws {
        let panel = WaiTooltipPanel()
        let size = panel.measure(text: "复制路径")
        XCTAssertLessThan(size.height, 30, "单行短文本不得意外折行")
        panel.setFrame(NSRect(origin: .zero, size: size), display: false)
        let container = try XCTUnwrap(panel.contentView)
        container.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(container.subviews.first as? NSTextField)
        XCTAssertEqual(label.alignment, .center)
        XCTAssertEqual(label.frame.minX, container.bounds.width - label.frame.maxX, accuracy: 0.5)

        // 实测渲染后的字形像素外接框，验证左右留白对称
        let rep = try XCTUnwrap(label.bitmapImageRepForCachingDisplay(in: label.bounds))
        label.cacheDisplay(in: label.bounds, to: rep)
        var minX = rep.pixelsWide
        var maxX = -1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                if (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                }
            }
        }
        XCTAssertGreaterThan(maxX, minX)
        let leftPad = label.frame.minX + CGFloat(minX) / (CGFloat(rep.pixelsWide) / label.bounds.width)
        let rightPad = (container.bounds.width - label.frame.maxX)
            + CGFloat(rep.pixelsWide - 1 - maxX) / (CGFloat(rep.pixelsWide) / label.bounds.width)
        XCTAssertEqual(leftPad, rightPad, accuracy: 1.5, "单行悬浮提示左右视觉留白应对称")
    }

    func testRichTextTooltipOverlayScansAndMergesAdjacentRanges() {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let baselineAreas = tv.trackingAreas.count
        let overlay = RichTextTooltipOverlay(textView: tv)
        let text = NSMutableAttributedString(string: "打开 ")
        text.append(NSAttributedString(string: "\u{FFFC}", attributes: [.waiTooltip: "/tmp/a.swift"]))
        text.append(NSAttributedString(string: "a.swift", attributes: [.waiTooltip: "/tmp/a.swift"]))
        tv.textStorage?.setAttributedString(text)
        overlay.reload(from: text)
        XCTAssertEqual(tv.trackingAreas.count - baselineAreas, 1, "相邻同文案的图标槽与正文合并为一个跟踪区")
        overlay.dismiss()
    }

    func testHoverTrackingSurvivesResizeWithoutDuplicateAreas() throws {
        let view = HoverTrackingNSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        view.updateTrackingAreas()
        let area = try XCTUnwrap(view.trackingAreas.first)
        XCTAssertTrue(area.options.contains([.mouseEnteredAndExited, .activeAlways, .inVisibleRect]))
        XCTAssertTrue(area.owner as? NSView === view)
        view.setFrameSize(NSSize(width: 120, height: 32))
        view.updateTrackingAreas()
        XCTAssertEqual(view.trackingAreas.count, 1)
        XCTAssertTrue(view.trackingAreas.first === area)
    }

    func testTextTrackingPreservesIndicesAndIsolatesOverlays() throws {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let first = TextTrackingAreas(indexKey: "first")
        let second = TextTrackingAreas(indexKey: "second")
        let rect = NSRect(x: 20, y: 10, width: 70, height: 12)
        first.rebuild(in: view, frames: [.zero, rect])
        second.rebuild(in: view, frames: [rect])
        XCTAssertEqual(first.count, 1)
        let area = try XCTUnwrap(view.trackingAreas.first { $0.userInfo?["first"] as? Int == 1 })
        XCTAssertEqual(area.rect, rect)
        first.rebuild(in: view, frames: [rect])
        XCTAssertFalse(view.trackingAreas.contains { $0 === area })
        first.remove(from: view)
        XCTAssertFalse(view.trackingAreas.contains { $0.userInfo?["first"] != nil })
        XCTAssertTrue(view.trackingAreas.contains { $0.userInfo?["second"] as? Int == 0 })
        second.remove(from: view)
    }

    func testScreenAnchorUsesButtonBoundsNotWindowVisibleRect() throws {
        let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 400, height: 200),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let btn1 = WaiTooltipAnchorView(frame: NSRect(x: 40, y: 120, width: 30, height: 30))
        let btn2 = WaiTooltipAnchorView(frame: NSRect(x: 260, y: 120, width: 30, height: 30))
        root.addSubview(btn1)
        root.addSubview(btn2)
        win.contentView = root

        let a1 = try XCTUnwrap(WaiTooltipAnchorView.screenAnchor(for: btn1)?.rect)
        let a2 = try XCTUnwrap(WaiTooltipAnchorView.screenAnchor(for: btn2)?.rect)
        XCTAssertEqual(a1, NSRect(x: 240, y: 320, width: 30, height: 30))
        XCTAssertEqual(a2, NSRect(x: 460, y: 320, width: 30, height: 30))
        XCTAssertNotEqual(a1, a2)
    }
}
