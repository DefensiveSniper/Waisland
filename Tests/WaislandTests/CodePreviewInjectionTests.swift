import JavaScriptCore
import XCTest
@testable import Waisland

/// 代码预览的内容注入:任意文件内容编码成脚本字面量后,在 JS 里原样取回,且不会提前闭合 script。
final class CodePreviewInjectionTests: XCTestCase {
    private func roundTrip(_ text: String, language: String?) throws -> (script: String, value: JSValue) {
        let script = CodePreviewInjection.script(text: text, language: language, lineCount: 3)
        let context = try XCTUnwrap(JSContext())
        var thrown: String?
        context.exceptionHandler = { _, exception in thrown = exception?.toString() }
        context.evaluateScript("var window = {};")
        context.evaluateScript(script)
        XCTAssertNil(thrown, "注入脚本必须是合法 JS")
        let value = try XCTUnwrap(context.evaluateScript("window.__waiPreview"))
        return (script, value)
    }

    func testHostileContentRoundTripsExactly() throws {
        let text = """
            </script><script>alert("x")</script>
            let s = "双引号 \\"转义\\"" + 'single' + `tpl ${a}`
            <!-- 注释 --> & &amp; \\u0041 \\n
            emoji 👩‍💻 中文 \u{2028} 行分隔 \u{2029} 段分隔 \u{0} NUL
            """
        let (script, value) = try roundTrip(text, language: "swift")
        XCTAssertEqual(value.forProperty("text").toString(), text)
        XCTAssertEqual(value.forProperty("language").toString(), "swift")
        XCTAssertEqual(value.forProperty("lineCount").toInt32(), 3)

        XCTAssertFalse(script.lowercased().contains("</script"))
        XCTAssertFalse(script.contains("<"), "尖括号一律转义,字面量放进 HTML 也不越界")
        XCTAssertFalse(script.contains("\u{2028}"))
        XCTAssertFalse(script.contains("\u{2029}"))
    }

    func testMissingLanguageStaysUndefined() throws {
        let (_, value) = try roundTrip("plain", language: nil)
        XCTAssertTrue(value.forProperty("language").isUndefined)
        XCTAssertEqual(value.forProperty("text").toString(), "plain")
    }

    func testScriptIsSingleAssignment() {
        let script = CodePreviewInjection.script(text: "a", language: "python", lineCount: 1)
        XCTAssertTrue(script.hasPrefix("window.__waiPreview = {"))
        XCTAssertTrue(script.hasSuffix("};"))
    }
}

/// 代码预览页只认模板目录里的本地文件,网页与目录外的文件一律拦下。
final class CodePreviewNavigationTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/wai-highlight", isDirectory: true)

    func testOnlyTemplateDirectoryIsAllowed() {
        XCTAssertTrue(CodePreviewWebView.allowsNavigation(to: root.appendingPathComponent("preview.html"), root: root))
        XCTAssertTrue(CodePreviewWebView.allowsNavigation(to: URL(string: "about:blank"), root: root))

        XCTAssertFalse(CodePreviewWebView.allowsNavigation(to: URL(string: "https://example.com"), root: root))
        XCTAssertFalse(CodePreviewWebView.allowsNavigation(to: URL(string: "data:text/html,hi"), root: root))
        XCTAssertFalse(CodePreviewWebView.allowsNavigation(to: URL(fileURLWithPath: "/etc/hosts"), root: root))
        XCTAssertFalse(CodePreviewWebView.allowsNavigation(
            to: URL(fileURLWithPath: "/tmp/wai-highlight/../secret.html"), root: root))
        XCTAssertFalse(CodePreviewWebView.allowsNavigation(
            to: URL(fileURLWithPath: "/tmp/wai-highlight-evil/preview.html"), root: root))
        XCTAssertFalse(CodePreviewWebView.allowsNavigation(to: nil, root: root))
    }
}
