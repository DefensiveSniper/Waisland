import XCTest
@testable import Waisland

@MainActor
final class IslandTransitionStateTests: XCTestCase {
    /// 正常展开必须经过 expanding，只有匹配 token 的 completion 才能显示稳定展开态。
    func testExpandCompletesOnlyWithCurrentToken() {
        var state = IslandTransitionState()

        let token = state.request(.expanded)

        XCTAssertNotNil(token)
        XCTAssertEqual(state.phase, .expanding)
        XCTAssertNil(state.settledMode)
        XCTAssertFalse(state.complete(token: token! &- 1, target: .expanded))
        XCTAssertEqual(state.phase, .expanding)
        XCTAssertTrue(state.complete(token: token!, target: .expanded))
        XCTAssertEqual(state.phase, .expanded)
        XCTAssertEqual(state.settledMode, .expanded)
    }

    /// 展开途中反向收起后，旧展开 completion 必须完全失效，不能把正文重新显示出来。
    func testReverseTransitionInvalidatesOldCompletion() {
        var state = IslandTransitionState()
        let expandToken = state.request(.expanded)!
        let collapseToken = state.request(.collapsed)!

        XCTAssertEqual(state.phase, .collapsing)
        XCTAssertFalse(state.complete(token: expandToken, target: .expanded))
        XCTAssertEqual(state.phase, .collapsing)
        XCTAssertTrue(state.complete(token: collapseToken, target: .collapsed))
        XCTAssertEqual(state.phase, .collapsed)
    }

    /// 同方向重复请求保持幂等，避免 summon、状态 publisher 和自动展开重复启动动画。
    func testRepeatedRequestsAreIdempotent() {
        var state = IslandTransitionState()

        XCTAssertNil(state.request(.collapsed))
        let token = state.request(.expanded)
        XCTAssertNotNil(token)
        XCTAssertNil(state.request(.expanded))
        XCTAssertEqual(state.generation, token)
    }

    /// 无动画路径同步落稳，供启动布局和 headless self-check 使用。
    func testSettleSkipsTransitionPhase() {
        var state = IslandTransitionState()
        _ = state.request(.expanded)

        state.settle(.collapsed)

        XCTAssertEqual(state.phase, .collapsed)
        XCTAssertEqual(state.settledMode, .collapsed)
    }
}
