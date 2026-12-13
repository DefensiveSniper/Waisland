import XCTest
@testable import Waisland

/// 卡片裁决后的岛姿态：放行（允许 / 提交）后 turn 还在跑，岛主动收回刘海；
/// 拒绝 = 中止整轮，留在展开态给用户看这一轮的收尾。
@MainActor
final class DecisionCardCollapseTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    private func makeApproval() -> ApprovalRequest {
        ApprovalRequest(command: "git push origin main", cwd: nil) { _ in }
    }

    private func makeQuestion() -> UserInputRequest {
        let q = UserInputQuestion(id: "q1", header: "范围", question: "改哪一块？",
                                  isSecret: false,
                                  options: [UserInputOption(label: "前端", description: "")])
        return UserInputRequest(questions: [q]) { _ in }
    }

    func testAllowCollapsesIsland() {
        let vm = IslandViewModel()
        vm.expand()
        vm.pendingApproval = makeApproval()
        vm.resolveApproval(approve: true)
        XCTAssertEqual(vm.mode, .collapsed, "允许后 turn 继续，岛应收回刘海")
    }

    func testDenyKeepsIslandExpanded() {
        let vm = IslandViewModel()
        vm.expand()
        vm.pendingApproval = makeApproval()
        vm.resolveApproval(approve: false)
        XCTAssertEqual(vm.mode, .expanded, "拒绝=中止整轮，岛留着展示收尾")
    }

    func testUserInputSubmitCollapsesIsland() {
        let vm = IslandViewModel()
        vm.expand()
        vm.pendingUserInput = makeQuestion()
        vm.resolveUserInput(["q1": ["前端"]])
        XCTAssertEqual(vm.mode, .collapsed, "答完问答卡后 turn 继续，岛应收回刘海")
    }

    func testDraftInComposerKeepsIslandExpanded() {
        let vm = IslandViewModel()
        vm.expand()
        vm.input = "还没发出去的草稿"
        vm.pendingApproval = makeApproval()
        vm.resolveApproval(approve: true)
        XCTAssertEqual(vm.mode, .expanded, "输入框里有草稿时不收，别把人打字打断")
    }

    func testAnotherPendingCardKeepsIslandExpanded() {
        let vm = IslandViewModel()
        vm.expand()
        vm.pendingUserInput = makeQuestion()   // 问答卡与审批卡可同时挂着
        vm.pendingApproval = makeApproval()
        vm.resolveApproval(approve: true)
        XCTAssertEqual(vm.mode, .expanded, "还有卡等着裁决就别收，否则收起又立刻弹开")
    }
}
