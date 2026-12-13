import XCTest
@testable import Waisland

/// 子智能体:派出那一步的解析、名字、状态投影,以及收起车道时仍露出运行中的子智能体。
@MainActor
final class SubagentTests: XCTestCase {

    private func spawnItem(status: String = "completed") -> [String: Any] {
        ["type": "collabAgentToolCall", "id": "call_1", "tool": "spawnAgent", "status": status,
         "senderThreadId": "main", "receiverThreadIds": ["child-1"],
         "prompt": "调研 GPU 规格和参考价。结果用表格给我。",
         "model": "gpt-6.1-terra", "reasoningEffort": "medium", "agentsStates": [:]]
    }

    func testSpawnItemBecomesRunningSubagentStep() throws {
        let step = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: spawnItem(), completed: true))
        XCTAssertEqual(step.title, "子智能体：调研 GPU 规格和参考价")
        XCTAssertEqual(step.state, .running, "调用返回不等于子智能体跑完")
        XCTAssertEqual(step.subagent?.threadID, "child-1")
        XCTAssertEqual(step.subagent?.model, "gpt-6.1-terra")
        XCTAssertEqual(step.subagent?.effort, "medium")
        XCTAssertEqual(step.raw, "调研 GPU 规格和参考价。结果用表格给我。")
    }

    func testFailedSpawnIsFailed() throws {
        let step = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: spawnItem(status: "failed"), completed: true))
        XCTAssertEqual(step.state, .failed)
    }

    func testOtherCollabToolsAreOrdinarySteps() throws {
        var item = spawnItem()
        item["tool"] = "wait"
        let step = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: item, completed: true))
        XCTAssertEqual(step.title, "等待子智能体")
        XCTAssertNil(step.subagent)
        XCTAssertEqual(step.state, .done)
    }

    func testRecordProjectsOntoSpawnStep() {
        var step = AgentStep(id: "call_1", title: "派出子智能体", detail: nil, state: .running,
                             subagent: SubagentLink(threadID: "child-1", prompt: "查 GPU"))
        var record = SubagentRecord(id: "child-1", prompt: "查 GPU")
        record.steps = ["a", "b", "c"].map { AgentStep(id: $0, title: $0, detail: nil, state: .done) }
        record.apply(to: &step)
        XCTAssertEqual(step.state, .running)
        XCTAssertEqual(step.subagent?.recent.map(\.id), ["b", "c"], "运行中挂最近两步")
        XCTAssertEqual(step.detail, "第 3 步")

        record.state = .done
        record.result = "整理好了\n细节"
        record.apply(to: &step)
        XCTAssertEqual(step.state, .done)
        XCTAssertEqual(step.subagent?.recent, [], "结束后不再挂步骤")
        XCTAssertEqual(step.detail, "3 步，整理好了")
        XCTAssertEqual(step.output, "整理好了\n细节")

        record.state = .stopped
        record.failure = nil
        record.apply(to: &step)
        XCTAssertEqual(step.state, .failed)
        XCTAssertEqual(step.failureNote, "已停止")
    }

    /// 收起的车道仍给运行中的子智能体(连同它挂的步骤)留出行高;结束后回到一行摘要。
    func testCollapsedLaneKeepsRunningSubagentVisible() {
        let inner = [AgentStep(id: "x", title: "搜索", detail: nil, state: .done),
                     AgentStep(id: "y", title: "读取", detail: nil, state: .running)]
        var spawn = AgentStep(id: "s", title: "子智能体：查 GPU", detail: nil, state: .running,
                              subagent: SubagentLink(threadID: "child-1", recent: inner))
        let plain = AgentStep(id: "p", title: "运行命令", detail: nil, state: .done)

        let row = MarkdownStepLaneSpec.stepRow, summary = MarkdownStepLaneSpec.summaryRow
        let pad = MarkdownStepLaneSpec.vPad * 2
        let collapsed = MarkdownStepLaneSpec(laneIndex: 0, steps: [plain, spawn], expanded: false)
        XCTAssertEqual(collapsed.height, summary + 3 * row + pad)
        let expanded = MarkdownStepLaneSpec(laneIndex: 0, steps: [plain, spawn], expanded: true)
        XCTAssertEqual(expanded.height, summary + 4 * row + pad)

        spawn.state = .done
        spawn.subagent?.recent = []
        let finished = MarkdownStepLaneSpec(laneIndex: 0, steps: [plain, spawn], expanded: false)
        XCTAssertEqual(finished.height, summary + pad)
    }

    /// 子线程的步骤先到、派出那一步后到:两边要接上,步骤投影到派出那一步。
    func testChildEventsBeforeSpawnStepStillLink() {
        let vm = IslandViewModel()
        let chat = vm.activeChat
        let message = ChatMessage(role: .assistant, text: "")
        chat.transcript.append(message)
        vm.center.updateSubagent(chat, "c") {
            $0.steps.append(AgentStep(id: "x", title: "搜索", detail: nil, state: .running))
        }
        XCTAssertNil(chat.subagent("c")?.spawnStepID)

        var spawn = AgentStep(id: "call", title: "派出子智能体", detail: nil, state: .running,
                              subagent: SubagentLink(threadID: "c", prompt: "查 GPU"))
        vm.center.mergeSpawnStep(chat, messageID: message.id, &spawn)
        XCTAssertEqual(chat.subagent("c")?.spawnStepID, "call")
        XCTAssertEqual(chat.subagent("c")?.messageID, message.id)
        XCTAssertEqual(spawn.subagent?.recent.map(\.id), ["x"])
        XCTAssertEqual(chat.dockedSubagents, ["c"])
        XCTAssertTrue(chat.hasRunningBackgroundWork)
    }
}
