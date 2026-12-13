import XCTest
import Combine
@testable import Waisland

/// 岛与主窗口两个界面共用一个会话中心:选中项、草稿与转发各管各的,卡片挂在会话上两边同步。
@MainActor
final class SurfaceStateTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
        UserDefaults.standard.removeObject(forKey: SettingsKeys.maxParallelSessions)
    }

    private func makeSurfaces() -> (IslandViewModel, SurfaceState) {
        let island = IslandViewModel()
        let window = SurfaceState(center: island.center)
        return (island, window)
    }

    func testTwoSurfacesKeepIndependentSelections() {
        let (island, window) = makeSurfaces()
        let main = island.center.mainChat
        XCTAssertTrue(window.selectedChat === main, "新界面默认选中主会话")

        window.newConversation()
        let side = window.selectedChat
        XCTAssertFalse(side === main)
        XCTAssertTrue(island.activeChat === main, "主窗口新建侧聊不改岛的选中项")

        window.input = "主窗口里打的字"
        XCTAssertEqual(island.input, "", "输入草稿按界面分开")

        island.switchTo(side)
        XCTAssertTrue(window.selectedChat === side)
        window.switchTo(main)
        XCTAssertTrue(island.activeChat === side, "主窗口切换不改岛的选中项")
        XCTAssertTrue(window.selectedChat === main)
    }

    func testEachSurfaceForwardsOnlyItsSelectedSessionInFull() async throws {
        let (island, window) = makeSurfaces()
        window.newConversation()
        let side = window.selectedChat
        var islandChanges = 0
        var windowChanges = 0
        let a = island.objectWillChange.sink { islandChanges += 1 }
        let b = window.objectWillChange.sink { windowChanges += 1 }
        defer { a.cancel(); b.cancel() }

        side.activity = "读取文件…"            // 不在状态点签名里:只有选中它的界面重算
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(windowChanges, 0)
        XCTAssertEqual(islandChanges, 0, "岛没选中这条侧聊,活动文案不该让它重算")

        side.isBusy = true                      // 状态点变了:岛的会话条要跟着变
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(islandChanges, 0)
    }

    func testAnsweringCardOnOneSurfaceClearsItOnBoth() {
        let (island, window) = makeSurfaces()
        var decision: Bool?
        island.center.mainChat.pendingApproval = ApprovalRequest(command: "git push", cwd: nil) { decision = $0 }
        XCTAssertNotNil(island.pendingApproval)
        XCTAssertNotNil(window.pendingApproval)

        window.resolveApproval(approve: true)
        XCTAssertEqual(decision, true)
        XCTAssertNil(island.pendingApproval, "主窗口答了,岛上的同一张卡随之消失")
    }

    func testClosingSessionMovesEverySurfaceShowingItBackToMain() {
        let (island, window) = makeSurfaces()
        window.newConversation()
        let side = window.selectedChat
        side.messages = [ChatMessage(role: .user, text: "查机票")]
        island.switchTo(side)

        island.center.closeSession(side)
        XCTAssertTrue(window.selectedChat === island.center.mainChat)
        XCTAssertTrue(island.activeChat === island.center.mainChat)
    }

    func testUnusedSideChatSurvivesWhileAnotherSurfaceStillShowsIt() {
        let (island, window) = makeSurfaces()
        let main = island.center.mainChat
        window.newConversation()
        let side = window.selectedChat
        island.switchTo(side)
        island.switchTo(main)
        XCTAssertTrue(island.center.chatSessions.contains { $0 === side }, "主窗口还开着它,岛切走时不能关")

        window.switchTo(main)
        XCTAssertFalse(island.center.chatSessions.contains { $0 === side }, "最后一个界面也切走后,空侧聊静默关掉")
    }

    func testClosedWindowNoLongerCountsAsForeground() {
        let (island, window) = makeSurfaces()
        window.newConversation()
        let side = window.selectedChat
        XCTAssertTrue(island.center.isForeground(side))
        window.isOpen = false
        XCTAssertFalse(island.center.isForeground(side))
    }

    func testFocusedWindowKeepsIslandFromPoppingOpen() {
        let (island, window) = makeSurfaces()
        let main = island.center.mainChat
        window.isFocused = true
        island.center.attend(main, .turnDone)
        XCTAssertEqual(island.mode, .collapsed, "主窗口正看着同一会话时,岛不弹出抢焦点")

        window.isFocused = false
        island.center.attend(main, .turnDone)
        XCTAssertEqual(island.mode, .expanded)
        island.cancelAutoCollapse()
    }

    func testIslandModeChangePublishesThroughSurface() {
        let island = IslandViewModel()
        var fired = false
        let sink = island.objectWillChange.sink { fired = true }
        defer { sink.cancel() }
        island.mode = .expanded
        XCTAssertTrue(fired, "子类上的 @Published 也要触发继承来的 objectWillChange")
    }
}
