import AppKit
import XCTest
@testable import Waisland

/// 用户地址栏支持搜索，智能体导航只接受地址。
final class BrowserAddressTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    func testBareDomainsBecomeHTTPS() {
        XCTAssertEqual(BrowserAddress.parse("example.com"), .web(URL(string: "https://example.com")!))
        XCTAssertEqual(BrowserAddress.parse("docs.swift.org/swift-book"),
                       .web(URL(string: "https://docs.swift.org/swift-book")!))
        XCTAssertEqual(BrowserAddress.parse("example.com:8443/a"),
                       .web(URL(string: "https://example.com:8443/a")!))
    }

    func testTildeAndAbsolutePaths() {
        XCTAssertEqual(BrowserAddress.parse("~/x.html"), .file(URL(fileURLWithPath: home + "/x.html")))
        XCTAssertEqual(BrowserAddress.parse("/tmp/design docs/../shell.html"),
                       .file(URL(fileURLWithPath: "/tmp/shell.html")))
        XCTAssertEqual(BrowserAddress.parse("/tmp/有 空格.html")?.url.path, "/tmp/有 空格.html")
    }

    @MainActor
    func testSearchOnAddressBarSubmission() throws {
        let session = BrowserSession(url: nil)
        session.address = "  C++ 中文 &x=1 #?%  "
        XCTAssertNil(session.displayedURL)
        session.submitAddress()
        let url = try XCTUnwrap(session.displayedURL)
        XCTAssertEqual(url.absoluteString, "https://www.google.com/search?q=C%2B%2B%20%E4%B8%AD%E6%96%87%20%26x%3D1%20%23%3F%25")
        XCTAssertNil(session.notice)
        XCTAssertEqual(BrowserAddress.addressBarURL("swift")?.query, "q=swift")
    }

    func testAddressBarPreservesNavigationAndRejectsInvalidAddresses() throws {
        for input in ["https://example.com/a?q=1", "example.com", "localhost:3000", "~/a b", "/tmp/文件", "file:///tmp/a"] {
            XCTAssertEqual(BrowserAddress.addressBarURL(input), try XCTUnwrap(BrowserAddress.parse(input)).url)
        }
        for input in [" ", "http://", "javascript:alert(1)", "mailto:a@b.com", "ftp://example.com",
                      "~nosuchuser-wai/x", "./secret", "../notes", "file:///tmp/a b"] {
            XCTAssertNil(BrowserAddress.addressBarURL(input), input)
        }
    }

    func testSuggestionRequestUsesOnlySearchText() throws {
        for input in ["", "https://example.org", "example.com", "localhost", "localhost:3000", "127.0.0.1",
                      "file:///tmp/x", "/tmp/私有", "~/a", "../x", "a@b", "user:secret", "key=secret"] {
            XCTAssertNil(BrowserAddress.suggestionURL(input), input)
        }
        let url = try XCTUnwrap(BrowserAddress.suggestionURL("中文 C++"))
        XCTAssertEqual(url.host, "suggestqueries.google.com")
        XCTAssertTrue(url.absoluteString.hasSuffix("q=%E4%B8%AD%E6%96%87%20C%2B%2B"))
    }

    func testSuggestionsStaySearchesAndRejectMismatchedResponses() {
        let data = Data(#"["sw",["sw","Swift","swift","  ","swift.org","file:///tmp/example","SwiftUI"]]"#.utf8)
        let items = BrowserSuggestion.suggestions(data, for: "sw")
        XCTAssertEqual(items, [.search("Swift"), .search("swift.org"), .search("SwiftUI")])
        XCTAssertEqual(items[1].url?.host, "www.google.com")
        XCTAssertEqual(BrowserSuggestion.suggestions(data, for: "swi"), [])
        XCTAssertEqual(BrowserSuggestion.suggestions(Data(), for: "sw"), [])
    }

    @MainActor
    func testHistoryAndSuggestionsKeepKeyboardSelection() async throws {
        let entry = BrowserHistory.Entry(url: URL(string: "https://example.org/语言")!, title: "Swift 文档", visitedAt: Date())
        XCTAssertEqual(BrowserSuggestion.local("语言", entries: [entry]), [.history(entry)])
        XCTAssertEqual(BrowserSuggestion.local("example", entries: [entry]), [.history(entry)])
        let panel = BrowserSuggestionPanel(frame: .zero)
        var opened: URL?
        panel.onChoose = { opened = $0 }
        panel.update("s", history: [entry]) { _ in XCTFail("输入已更新"); return Data() }
        panel.update("swift", history: [entry]) { _ in Data(#"["swift",["swift language","swiftui"]]"#.utf8) }
        XCTAssertEqual(panel.items, [.history(entry)])
        XCTAssertFalse(panel.handle(#selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(panel.handle(#selector(NSResponder.moveDown(_:))))
        for _ in 0..<100 where panel.items.count == 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.items, [.history(entry), .search("swift language"), .search("swiftui")])
        XCTAssertEqual(panel.selection, 0)
        XCTAssertTrue(panel.handle(#selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(panel.handle(#selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(opened, BrowserAddress.searchURL("swift language"))
        XCTAssertTrue(panel.isHidden)
        panel.update("example.org", history: [entry])
        XCTAssertTrue(panel.handle(#selector(NSResponder.moveUp(_:))))
        XCTAssertTrue(panel.handle(#selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(opened, entry.url)
    }

    @MainActor
    func testEscCancelsPendingAndLateResults() async throws {
        let panel = BrowserSuggestionPanel(frame: .zero)
        var response: CheckedContinuation<Data, Never>?
        panel.update("test", history: []) { _ in await withCheckedContinuation { response = $0 } }
        for _ in 0..<100 where response == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(response)
        XCTAssertTrue(panel.handle(#selector(NSResponder.cancelOperation(_:))))
        response?.resume(returning: Data(#"["test",["test case"]]"#.utf8))
        await Task.yield()
        XCTAssertTrue(panel.isHidden)
        XCTAssertTrue(panel.items.isEmpty)
    }

    @MainActor
    func testSuggestionClickOpensOriginalHistoryURL() throws {
        let session = BrowserSession(url: nil)
        let pane = BrowserPaneNSView(session: session, surface: nil)
        pane.frame = CGRect(x: 0, y: 0, width: 420, height: 340)
        let host = FlippedNSView(frame: CGRect(x: 0, y: 0, width: 820, height: 340))
        host.addSubview(pane)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        SnapshotRenderer.hideFromScreen(window)
        window.orderFrontRegardless()
        pane.layoutSubtreeIfNeeded()
        defer { pane.panelTabWillUnmount(); window.orderOut(nil) }
        let panel = try XCTUnwrap(pane.subviews.compactMap { $0 as? BrowserSuggestionPanel }.first)
        let entry = BrowserHistory.Entry(url: URL(string: "https://example.org/guide#demo")!, title: "示例", visitedAt: Date())
        panel.update("example.org", history: [entry])
        func findAddress(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            for child in view.subviews {
                if let field = findAddress(in: child) { return field }
            }
            return nil
        }
        let field = try XCTUnwrap(findAddress(in: pane))
        let box = try XCTUnwrap(field.superview)
        for width: CGFloat in [420, 820, 420] {
            pane.setFrameSize(CGSize(width: width, height: 340))
            pane.layoutSubtreeIfNeeded()
            let address = box.convert(box.bounds, to: pane)
            XCTAssertEqual(panel.frame.minX, address.minX)
            XCTAssertEqual(panel.frame.maxX, address.maxX)
        }
        XCTAssertEqual(panel.items, [.history(entry)])
        XCTAssertFalse(panel.frame.isEmpty)
        XCTAssertTrue(pane.bounds.contains(panel.frame))
        panel.layoutSubtreeIfNeeded()
        let cell = try XCTUnwrap(panel.itemCellForTesting(itemIndex: 0))
        let point = cell.convert(CGPoint(x: 20, y: 12), to: nil)
        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        XCTAssertTrue(pane.hitTest(host.convert(point, from: nil)) === cell)
        cell.mouseDown(with: mouse(.leftMouseDown))
        cell.mouseUp(with: mouse(.leftMouseUp))
        XCTAssertEqual(session.displayedURL, entry.url)
        XCTAssertTrue(panel.isHidden)
        XCTAssertEqual(field.stringValue, "example.org/guide#demo")
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertEqual(field.stringValue, entry.url.absoluteString)
    }

    func testJunkIsRejected() {
        for junk in ["", "   ", "hello world", "foo", "javascript:alert(1)", "mailto:a@b.com",
                     "ftp://example.com", "http://", "v1.2.3", "~nosuchuser-wai/x.html"] {
            XCTAssertNil(BrowserAddress.parse(junk), junk)
        }
    }
}
