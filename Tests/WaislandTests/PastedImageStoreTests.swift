import XCTest
@testable import Waisland

/// 用户发出去的图:新粘贴落在 pasted_images/<日期>/,旧会话原图被删时从 rollout 补回,
/// resume 后用户气泡里的图不再空着。
@MainActor
final class PastedImageStoreTests: XCTestCase {
    private var root: URL!
    /// 1×1 PNG,足够验证「解码后原样落盘」。
    private let pngBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-pasted-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    // MARK: - 落盘位置

    func testNewPasteGoesUnderDayDirectory() throws {
        let now = Date()
        let url = try PastedImageStore.newPasteURL(now: now, root: root)
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, day(now))
        XCTAssertEqual(url.pathExtension, "png")
        XCTAssertNotNil(url.lastPathComponent.range(
            of: #"^\d{6}-[0-9A-F]{8}\.png$"#, options: .regularExpression), url.lastPathComponent)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: url.deletingLastPathComponent().path, isDirectory: &isDir) && isDir.boolValue)
    }

    // MARK: - 补回

    func testRestoreWritesOnceAndReuses() throws {
        let date = Date()
        let path = try XCTUnwrap(PastedImageStore.restore(
            dataURL: "data:image/png;base64,\(pngBase64)",
            originalPath: "/var/folders/T/wai-paste-45BF7470.png", date: date, root: root))
        XCTAssertEqual(path, root.appendingPathComponent(day(date))
            .appendingPathComponent("restored-wai-paste-45BF7470.png").path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)),
                       Data(base64Encoded: pngBase64))

        // 再 resume 一次:同一路径,不重写。
        try Data("sentinel".utf8).write(to: URL(fileURLWithPath: path))
        let again = PastedImageStore.restore(
            dataURL: "data:image/png;base64,\(pngBase64)",
            originalPath: "/var/folders/T/wai-paste-45BF7470.png", date: date, root: root)
        XCTAssertEqual(again, path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("sentinel".utf8))
    }

    func testRestoreRejectsNonImageData() {
        XCTAssertNil(PastedImageStore.restore(dataURL: "https://example.com/a.png",
                                              originalPath: "/x/a.png", date: Date(), root: root))
        XCTAssertNil(PastedImageStore.restore(dataURL: "data:text/plain;base64,aGk=",
                                              originalPath: "/x/a.png", date: Date(), root: root))
    }

    // MARK: - resume

    private func writeRollout(_ records: [[String: Any]]) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lines = try records.map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }
        let url = root.appendingPathComponent("rollout.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 内核记录的用户消息形态:正文 + 路径行,随后 `<image … path="…">` + input_image。
    private func userTurn(path: String, embedded: Bool) -> [[String: Any]] {
        var content: [[String: Any]] = [["type": "input_text", "text": "看这个\n\(path)"]]
        if embedded {
            content += [
                ["type": "input_text", "text": "<image name=[Image #1] path=\"\(path)\">"],
                ["type": "input_image", "image_url": "data:image/png;base64,\(pngBase64)"],
                ["type": "input_text", "text": "</image>"],
            ]
        }
        return [
            ["timestamp": "2026-10-24T12:38:00.000Z", "type": "response_item",
             "payload": ["type": "message", "role": "user", "content": content]],
            ["timestamp": "2026-10-24T12:38:00.010Z", "type": "event_msg",
             "payload": ["type": "user_message", "message": "看这个\n\(path)",
                         "local_images": [path]]],
        ]
    }

    func testResumeRestoresDeletedUserImage() throws {
        let gone = "/var/folders/T/wai-paste-DEADBEEF.png"
        let url = try writeRollout(userTurn(path: gone, embedded: true))

        let user = try XCTUnwrap(SessionStore.transcript(of: url, imageRoot: root).first)
        XCTAssertEqual(user.text, "看这个")
        let sentAt = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-24T12:38:00Z"))
        let restored = root.appendingPathComponent(day(sentAt))
            .appendingPathComponent("restored-wai-paste-DEADBEEF.png").path
        XCTAssertEqual(user.imagePaths, [restored], "原图被删:换成补回的那份")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored))
    }

    func testResumeKeepsExistingImagePath() throws {
        let existing = try PastedImageStore.newPasteURL(root: root)
        try Data(base64Encoded: pngBase64)!.write(to: existing)
        let url = try writeRollout(userTurn(path: existing.path, embedded: true))

        let user = try XCTUnwrap(SessionStore.transcript(of: url, imageRoot: root).first)
        XCTAssertEqual(user.imagePaths, [existing.path], "原图还在就不动")
    }

    func testResumeWithoutEmbeddedDataKeepsPath() throws {
        let gone = "/var/folders/T/wai-paste-0000AAAA.png"
        let url = try writeRollout(userTurn(path: gone, embedded: false))

        let user = try XCTUnwrap(SessionStore.transcript(of: url, imageRoot: root).first)
        XCTAssertEqual(user.imagePaths, [gone], "无从补回:保留原路径,气泡显示占位")
    }
}
