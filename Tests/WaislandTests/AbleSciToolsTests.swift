import XCTest
@testable import Waisland

/// 科研通工具面:全部暴露、全部不走内核审批(确认卡由岛按档位自己弹)、结果折叠规则。
@MainActor
final class AbleSciToolsTests: XCTestCase {

    private func tool(_ name: String) -> [String: Any]? {
        EventKitHTTPServer.mcpTools().first { $0["name"] as? String == name }
    }

    func testAllToolsExposed() {
        let names = Set(EventKitHTTPServer.mcpTools().compactMap { $0["name"] as? String })
        XCTAssertEqual(AbleSciTools.definitions.count, 7)
        XCTAssertTrue(AbleSciTools.names.isSubset(of: names))
        let defined = Set(AbleSciTools.definitions.compactMap { $0["name"] as? String })
        XCTAssertEqual(defined, AbleSciTools.names)
    }

    /// 内核判定 destructiveHint || openWorldHint(缺省都是 true);任何一个科研通工具都不能让内核弹卡,
    /// 否则 Auto 档也会问。
    func testNoToolTriggersKernelApproval() {
        for name in AbleSciTools.names {
            let a = tool(name)?["annotations"] as? [String: Any]
            XCTAssertNotNil(a, name)
            if a?["readOnlyHint"] as? Bool == true { continue }
            XCTAssertEqual(a?["destructiveHint"] as? Bool, false, name)
            XCTAssertEqual(a?["openWorldHint"] as? Bool, false, name)
        }
    }

    func testPublishHasNoPointParameter() {
        let schema = tool("ablesci_assist_publish")?["inputSchema"] as? [String: Any]
        let props = schema?["properties"] as? [String: Any] ?? [:]
        XCTAssertNil(props["point"])
        XCTAssertEqual(schema?["required"] as? [String], ["title"])
    }

    func testOutcomeErrorOnlyWhenErrorField() {
        XCTAssertTrue(AbleSciTools.outcome(["ok": false, "confidence": "low"]).ok)   // 校验没过不是故障
        let bad = AbleSciTools.outcome(["ok": false, "error": "need_credentials", "msg": "x"])
        XCTAssertFalse(bad.ok)
        XCTAssertTrue(bad.message.contains("need_credentials"))
    }
}
