import EventKit
import XCTest
@testable import Waisland

/// 日历与提醒工具的参数解析和编解码(不碰 EKEventStore,无需 TCC)。
final class EventKitCodecTests: XCTestCase {

    // MARK: ToolArgs

    func testUpdateDistinguishesAbsentClearAndSet() {
        let a = ToolArgs(["notes": "", "url": NSNull(), "location": "none", "title": "新标题"])
        XCTAssertNil(a.update("due"))
        XCTAssertEqual(a.update("notes"), .some(nil))
        XCTAssertEqual(a.update("url"), .some(nil))
        XCTAssertEqual(a.update("location"), .some(nil))
        XCTAssertEqual(a.update("title"), .some("新标题"))
    }

    func testListsAcceptArraysJSONStringsAndCSV() throws {
        XCTAssertEqual(try ToolArgs(["ids": ["a", "b"]]).strings("ids"), ["a", "b"])
        XCTAssertEqual(try ToolArgs(["ids": "[\"a\",\"b\"]"]).strings("ids"), ["a", "b"])
        XCTAssertEqual(try ToolArgs(["ids": "a, b"]).strings("ids"), ["a", "b"])
        XCTAssertEqual(try ToolArgs(["alarms": [15, "30"]]).ints("alarms"), [15, 30])
        XCTAssertEqual(try ToolArgs(["alarms": []]).ints("alarms"), [])
        XCTAssertThrowsError(try ToolArgs(["alarms": ["soon"]]).ints("alarms"))
    }

    func testObjectAcceptsJSONString() throws {
        let o = try ToolArgs(["recurrence": "{\"frequency\":\"weekly\"}"]).object("recurrence")
        XCTAssertEqual(o?["frequency"] as? String, "weekly")
    }

    func testBadDateIsAnErrorNotIgnored() {
        XCTAssertThrowsError(try ToolArgs(["due": "明天下午"]).date("due"))
        XCTAssertNoThrow(try ToolArgs(["due": "2026-06-10T15:00"]).date("due"))
    }

    func testDateOnlyRangeEndIncludesThatDay() throws {
        let end = try XCTUnwrap(try ToolArgs(["end": "2026-06-10"]).rangeEnd("end"))
        XCTAssertEqual(EventKitCodec.iso(end), "2026-06-11T00:00")
        let exact = try XCTUnwrap(try ToolArgs(["end": "2026-06-10T18:30"]).rangeEnd("end"))
        XCTAssertEqual(EventKitCodec.iso(exact), "2026-06-10T18:30")
    }

    // MARK: 时间

    func testParseDateFormats() {
        for s in ["2026-06-10T15:00", "2026-06-10 15:00", "2026-06-10+15:00", "2026-06-10T15:00:00"] {
            XCTAssertEqual(EventKitCodec.parseDate(s).map(EventKitCodec.iso), "2026-06-10T15:00", s)
        }
        XCTAssertEqual(EventKitCodec.parseDate("2026-06-10").map(EventKitCodec.day), "2026-06-10")
        XCTAssertTrue(EventKitCodec.isDateOnly("2026-06-10"))
        XCTAssertFalse(EventKitCodec.isDateOnly("2026-06-10T09:00"))
    }

    func testDueComponentsKeepDateOnlyShape() throws {
        let d = try XCTUnwrap(EventKitCodec.parseDate("2026-06-10T09:30"))
        XCTAssertEqual(EventKitCodec.string(from: EventKitCodec.components(d, dateOnly: true)), "2026-06-10")
        XCTAssertEqual(EventKitCodec.string(from: EventKitCodec.components(d, dateOnly: false)), "2026-06-10T09:30")
    }

    func testComponentsHonorTheirOwnTimeZone() throws {
        var utc = DateComponents(year: 2026, month: 11, day: 16, hour: 1, minute: 0)
        utc.timeZone = TimeZone(identifier: "UTC")
        let local = try XCTUnwrap(EventKitCodec.date(from: utc))
        XCTAssertEqual(local, ISO8601DateFormatter().date(from: "2026-11-16T01:00:00Z"))
    }

    // MARK: 重复规则

    private func roundTrip(_ obj: [String: Any]) throws -> RecurrenceDTO {
        let rule = try XCTUnwrap(try EventKitCodec.recurrenceRule(obj))
        return EventKitCodec.recurrenceDTO(rule)
    }

    func testRecurrenceRoundTrip() throws {
        XCTAssertEqual(try roundTrip(["frequency": "daily"]), RecurrenceDTO(frequency: "daily"))
        XCTAssertEqual(try roundTrip(["frequency": "weekly", "interval": 2, "days_of_week": ["mon", "Friday"], "count": 10]),
                       RecurrenceDTO(frequency: "weekly", interval: 2, daysOfWeek: ["mon", "fri"], count: 10))
        XCTAssertEqual(try roundTrip(["frequency": "monthly", "days_of_week": ["2tue", "-1fri"]]),
                       RecurrenceDTO(frequency: "monthly", daysOfWeek: ["2tue", "-1fri"]))
        XCTAssertEqual(try roundTrip(["frequency": "monthly", "days_of_month": [1, -1], "until": "2026-12-31"]),
                       RecurrenceDTO(frequency: "monthly", daysOfMonth: [1, -1], until: "2026-12-31"))
        XCTAssertEqual(try roundTrip(["frequency": "yearly", "months": [3]]),
                       RecurrenceDTO(frequency: "yearly", months: [3]))
    }

    func testRecurrenceNoneClears() throws {
        XCTAssertNil(try EventKitCodec.recurrenceRule(["frequency": "none"]))
    }

    func testRecurrenceRejectsInconsistentSpecs() {
        let bad: [[String: Any]] = [
            ["frequency": "hourly"],
            ["frequency": "daily", "days_of_week": ["mon"]],
            ["frequency": "weekly", "days_of_week": ["2tue"]],
            ["frequency": "weekly", "days_of_month": [1]],
            ["frequency": "monthly", "months": [3]],
            ["frequency": "monthly", "days_of_month": [0]],
            ["frequency": "daily", "interval": 0],
            ["frequency": "daily", "until": "2026-12-31", "count": 3],
            ["frequency": "weekly", "days_of_week": ["someday"]],
        ]
        for obj in bad { XCTAssertThrowsError(try EventKitCodec.recurrenceRule(obj), "\(obj)") }
    }
}
