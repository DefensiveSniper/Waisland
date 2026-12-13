import AppKit
import XCTest
@testable import Waisland

@MainActor
final class ActivityObserverExclusionTests: XCTestCase {
    /// 改名后不再靠写死的旧名排除自己:按本进程的 app 名整名匹配,大小写不敏感。
    func testOwnAppIsExcludedByItsRunningName() {
        let name = NSRunningApplication.current.localizedName ?? ProcessInfo.processInfo.processName
        XCTAssertTrue(ActivityObserver.isExcluded(name))
        XCTAssertTrue(ActivityObserver.isExcluded(name.uppercased()))
        XCTAssertFalse(ActivityObserver.isExcluded(name + " Companion"), "只认整名,名字里带它的别的 app 照常观察")
    }

    func testPasswordManagersStayExcluded() {
        XCTAssertTrue(ActivityObserver.isExcluded("1Password 8"))
        XCTAssertTrue(ActivityObserver.isExcluded("钥匙串访问"))
    }
}
