import XCTest
@testable import Waisland

/// 引用来源表的查表契约。
///
/// 关键在 URL 归一化：模型写进正文的 URL 与检索结果返回的 URL 常有尾斜杠/fragment 差异，
/// 逐字比对会大面积查不到，hover 气泡就只能显示裸域名——功能看似"有"实则形同虚设。
final class CitationSourceStoreTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CitationSourceStore.shared.resetForTesting()
    }

    func testLooksUpRecordedSource() {
        CitationSourceStore.shared.record(
            sources: [(url: "https://www.hltv.org/events", title: "HLTV.org")],
            provider: "brave")
        let hit = CitationSourceStore.shared.source(for: "https://www.hltv.org/events")
        XCTAssertEqual(hit?.title, "HLTV.org")
        XCTAssertEqual(hit?.provider, "brave")
    }

    func testTrailingSlashAndFragmentAreNormalized() {
        CitationSourceStore.shared.record(
            sources: [(url: "https://liquipedia.net/counterstrike/IEM", title: "Liquipedia")],
            provider: "doubao")
        // 模型正文里常见的两种写法都应命中同一条来源。
        XCTAssertEqual(
            CitationSourceStore.shared.source(for: "https://liquipedia.net/counterstrike/IEM/")?.title,
            "Liquipedia")
        XCTAssertEqual(
            CitationSourceStore.shared.source(for: "https://liquipedia.net/counterstrike/IEM#results")?.title,
            "Liquipedia")
    }

    func testLaterRecordWinsForSameURL() {
        let url = "https://example.com/a"
        CitationSourceStore.shared.record(sources: [(url: url, title: "旧")], provider: "brave")
        CitationSourceStore.shared.record(sources: [(url: url, title: "新")], provider: "doubao")
        let hit = CitationSourceStore.shared.source(for: url)
        XCTAssertEqual(hit?.title, "新")
        XCTAssertEqual(hit?.provider, "doubao")
    }
}
