import AppKit
import XCTest
@testable import Waisland

/// 弹出月历:选一天、拖选一段、每月几号,以及指针位置落在哪一格。
@MainActor
final class CalendarPopoverTests: XCTestCase {
    private let now = JobSchedule.parseLocalDateTime("2026-11-30T11:00")!

    private func make(_ mode: CalendarModel.Mode) -> (CalendarModel, () -> [CalendarModel.Result]) {
        let model = CalendarModel(mode: mode, now: now)
        var results: [CalendarModel.Result] = []
        model.onResult = { results.append($0) }
        return (model, { results })
    }

    private func frame(_ target: CalendarModel.Target, in model: CalendarModel) -> CGRect {
        CalendarLayout.targets(model).first { $0.target == target }!.frame
    }

    /// 用真的鼠标事件走一遍 `CalendarInput`
    private func drag(_ model: CalendarModel, _ path: [CalendarModel.Target]) {
        let size = CalendarLayout.size(monthDays: model.isMonthDays)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let input = CalendarInput(frame: NSRect(origin: .zero, size: size), model: model)
        window.contentView = input
        func event(_ type: NSEvent.EventType, _ target: CalendarModel.Target) -> NSEvent {
            let rect = frame(target, in: model)
            return NSEvent.mouseEvent(with: type, location: NSPoint(x: rect.midX, y: size.height - rect.midY),
                                      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        input.mouseDown(with: event(.leftMouseDown, path[0]))
        for step in path.dropFirst() { input.mouseDragged(with: event(.leftMouseDragged, step)) }
        input.mouseUp(with: event(.leftMouseUp, path.last!))
    }

    func testPickingOneDayAndClearing() {
        let (model, results) = make(.day(selected: "2026-12-05", clearTitle: "不限"))
        XCTAssertEqual(model.title, "2026 年 12 月")
        XCTAssertTrue(model.isSelected(.date("2026-12-05")))
        drag(model, [.date("2026-12-10"), .date("2026-12-12")])
        drag(model, [.clear])
        XCTAssertEqual(results(), [.day("2026-12-12"), .cleared])
    }

    func testRangeDragsEitherWayAndSkipsPastDays() {
        let (model, results) = make(.range(marked: ["2026-12-25", "2026-12-31..2027-01-03"]))
        XCTAssertEqual(model.title, "2026 年 11 月")
        drag(model, [.date("2026-11-29")])
        XCTAssertEqual(results(), [], "过去的日子点不动")
        model.turn(1)
        XCTAssertTrue(model.isMarked(.date("2026-12-25")) && model.isMarked(.date("2026-12-31")))
        drag(model, [.date("2026-12-10"), .date("2026-12-07")])
        drag(model, [.date("2026-12-20")])
        drag(model, [.date("2026-12-28"), .next])
        XCTAssertEqual(results(), [.range("2026-12-07..2026-12-10"), .range("2026-12-20"), .range("2026-12-28")])
        XCTAssertEqual(model.title, "2026 年 12 月", "拖到翻月按钮上不翻页")
        drag(model, [.next])
        XCTAssertEqual(model.title, "2027 年 1 月")
        XCTAssertEqual(model.cells.prefix(5).compactMap { $0 }, [.date("2027-01-01")], "2027 年元旦是周五")
    }

    func testMonthDaysToggleDragAndLastDay() {
        let (model, results) = make(.monthDays(days: [1, 15], last: false))
        drag(model, [.number(20)])
        drag(model, [.number(5), .number(8)])
        drag(model, [.number(15)])
        drag(model, [.lastDay])
        drag(model, [.number(6), .number(7)])
        drag(model, [.number(30), .lastDay])
        XCTAssertEqual(results().last, .monthDays([1, 5, 8, 20, 30], last: true))
        XCTAssertEqual(results().count, 6)
        XCTAssertEqual(JobSchedule.monthDayLabels([1, 5, 6, 7, 8, 20, -1]), ["1 日", "5 到 8 日", "20 日", "最后一天"])
    }

    func testCellsNeverOverlapAndStayInside() {
        for mode in [CalendarModel.Mode.day(selected: "2027-05-01", clearTitle: "不限"), .monthDays(days: [], last: false)] {
            let model = CalendarModel(mode: mode, now: now)
            let bounds = CGRect(origin: .zero, size: CalendarLayout.size(monthDays: model.isMonthDays))
            let targets = CalendarLayout.targets(model)
            for (i, a) in targets.enumerated() {
                XCTAssertTrue(bounds.contains(a.frame), "\(a.target)")
                XCTAssertEqual(CalendarLayout.hit(CGPoint(x: a.frame.midX, y: a.frame.midY), in: model), a.target)
                for b in targets[(i + 1)...] { XCTAssertFalse(a.frame.intersects(b.frame), "\(a.target) \(b.target)") }
            }
        }
    }

    func testPopoverStaysOnScreenBelowOrAbove() {
        let visible = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let size = CalendarLayout.size(monthDays: false)
        let below = CalendarPopover.frame(size: size, anchor: NSRect(x: 100, y: 500, width: 60, height: 22), visible: visible)
        XCTAssertEqual(below.side, .below)
        XCTAssertEqual(below.frame.maxY, 494)
        let above = CalendarPopover.frame(size: size, anchor: NSRect(x: 960, y: 60, width: 30, height: 22), visible: visible)
        XCTAssertEqual(above.side, .above)
        XCTAssertEqual(above.frame.minY, 88)
        XCTAssertTrue(visible.contains(above.frame))
    }
}
