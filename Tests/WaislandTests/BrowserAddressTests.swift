import XCTest
@testable import Waisland

/// 内置浏览器地址栏:网址、裸域名、`~` 与绝对路径,认不出的输入不加载。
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

    func testJunkIsRejected() {
        for junk in ["", "   ", "hello world", "foo", "javascript:alert(1)", "mailto:a@b.com",
                     "ftp://example.com", "http://", "v1.2.3", "~nosuchuser-wai/x.html"] {
            XCTAssertNil(BrowserAddress.parse(junk), junk)
        }
    }
}
