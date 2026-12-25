import XCTest
@testable import Waisland

/// 处理过程折叠(定稿方案 C)的数据层回归:
/// item 事件 → AgentStep 提炼、同 id 覆盖、文本水位分 circle、turn 收尾归敛,
/// 以及与报错横幅的共存。UI 侧(单行轮换/缩进树/尾部箭头)由真机手测验收。
@MainActor
final class TurnStepsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        KeychainStore.bypass = true
    }

    // MARK: - stepSnapshot:item 字典 → 步骤快照

    func testStepSnapshotCommandFailureUsesOutputTail() {
        let item: [String: Any] = [
            "type": "commandExecution", "id": "c1",
            "command": "pytest -q\nsecond line ignored",
            "status": "failed",
            "aggregatedOutput": "....\n2 failed, 43 passed\n",
            "exitCode": 1,
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.title, "运行 pytest…")
        XCTAssertEqual(step?.detail, "pytest -q", "摘要只取命令首行")
        XCTAssertEqual(step?.state, .failed)
        XCTAssertEqual(step?.failureNote, "2 failed, 43 passed", "失败原因优先取输出尾行")
    }

    func testStepSnapshotNonZeroExitCodeWithoutStatusStillFails() {
        let item: [String: Any] = [
            "type": "commandExecution", "id": "c2",
            "command": "false", "exitCode": 2,
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.state, .failed)
        XCTAssertEqual(step?.failureNote, "退出码 2")
    }

    func testStepSnapshotDeclinedKeepsApprovalNote() {
        let item: [String: Any] = [
            "type": "commandExecution", "id": "c3",
            "command": "rm -rf /tmp/x", "status": "declined",
            "aggregatedOutput": "whatever",
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.state, .failed)
        XCTAssertEqual(step?.failureNote, "未获批准", "拒绝原因不被输出尾行覆盖")
    }

    func testStepSnapshotFileChangeDiffStat() {
        let item: [String: Any] = [
            "type": "fileChange", "id": "f1", "status": "completed",
            "changes": [
                ["path": "/repo/app-desktop/tools/skysight/rollup.py", "kind": "update",
                 "diff": "+++ a\n--- b\n+one\n+two\n-three\n"],
            ],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.title, "编辑文件…")
        XCTAssertEqual(step?.detail, "rollup.py +2 −1", "文件名 + ± 行数(不计 +++/--- 头)")
        XCTAssertEqual(step?.state, .done)
    }

    func testStepSnapshotMcpToolCallCarriesArgumentsAndResult() {
        let item: [String: Any] = [
            "type": "mcpToolCall", "id": "m1", "server": "waisland", "tool": "recall",
            "status": "completed",
            "arguments": ["query": "llmfit 本机硬件", "k": 5],
            "result": ["content": [["type": "text", "text": "[{\"kind\": \"media\"}]"]]],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.title, "调用 recall…")
        XCTAssertEqual(step?.detail, "llmfit 本机硬件  k=5，来自 waisland",
                       "行内摘要先给主参数,server 殿后")
        XCTAssertEqual(step?.raw, "{\n  \"k\" : 5,\n  \"query\" : \"llmfit 本机硬件\"\n}",
                       "详情窗的输入是参数原文,不是 server 名")
        XCTAssertEqual(step?.output, "[{\"kind\": \"media\"}]")
    }

    func testStepSnapshotMcpImageBlockDoesNotFloodOutput() {
        let item: [String: Any] = [
            "type": "mcpToolCall", "id": "m2", "server": "s", "tool": "shot",
            "status": "completed", "arguments": [:],
            "result": ["content": [["type": "image", "data": String(repeating: "A", count: 5000)]]],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.output, "[图片]", "base64 图片不铺进详情窗")
        XCTAssertEqual(step?.detail, "s", "无参数时行内退回 server 名")
        XCTAssertEqual(step?.raw, "{\n\n}", "无参数照实显示空对象,不回退成 server 名")
    }

    func testStepSnapshotDynamicToolCallCarriesContentItems() {
        let item: [String: Any] = [
            "type": "dynamicToolCall", "id": "d1", "tool": "search", "status": "completed",
            "arguments": ["q": "notch"],
            "contentItems": [["type": "inputText", "text": "3 hits"]],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.raw, "{\n  \"q\" : \"notch\"\n}")
        XCTAssertEqual(step?.output, "3 hits")
    }

    // MARK: - resume 链:rollout → 步骤快照(与实时链同词形)

    func testRolloutMcpStepMatchesLiveWording() {
        let made = SessionStore.rolloutStep(id: "call-1", name: "recall",
                                            args: ["query": "llmfit 本机硬件", "k": 5],
                                            rawInput: nil, namespace: "mcp__waisland")
        XCTAssertEqual(made?.step.title, "调用 recall…")
        XCTAssertEqual(made?.step.detail, "llmfit 本机硬件  k=5，来自 waisland",
                       "resume 链与实时链同一词形,server 来自 namespace 去 `mcp__` 前缀")
        XCTAssertEqual(made?.step.raw, "{\n  \"k\" : 5,\n  \"query\" : \"llmfit 本机硬件\"\n}")
    }

    func testWebSearchClientProviderShowsSources() {
        let item: [String: Any] = [
            "type": "webSearch", "id": "w2", "query": "notch panel",
            "provider": "brave", "status": "completed",
            "action": ["type": "search", "query": "notch panel",
                       "queries": ["notch panel", "NSPanel notch macOS"]],
            "sources": [["url": "https://a.example/1", "title": "A"],
                        ["url": "https://b.example/2", "title": ""]],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.raw, "notch panel\nNSPanel notch macOS", "多条检索词都要能看到")
        XCTAssertEqual(step?.output,
                       "1. A\n   https://a.example/1\n2. https://b.example/2\n   https://b.example/2",
                       "编号与正文角标同序,无标题时退回 URL")
    }

    func testWebSearchHostedHasNoSourcesToShow() {
        let item: [String: Any] = [
            "type": "webSearch", "id": "w3", "query": "llmfit",
            "provider": "web_search", "status": "completed", "sources": [],
        ]
        let step = AppServerBridge.stepSnapshot(forItem: item, completed: true)
        XCTAssertEqual(step?.raw, "llmfit", "单条检索词退回主 query")
        XCTAssertNil(step?.output, "hosted 结果不回流本机,不编造输出")
    }

    func testRolloutWebSearchOutputCollapsesToSourceList() {
        let raw = """
        {"citation_format":"Cite every fact …","query":"claude tag",\
        "results":[{"ref":1,"title":"Claude in Slack","url":"https://x.example/a",\
        "snippet":"…"},{"ref":2,"title":"Setup","url":"https://x.example/b"}]}
        """.replacingOccurrences(of: "\\\n", with: "")
        XCTAssertEqual(SessionStore.webSearchResultText(raw),
                       "1. Claude in Slack\n   https://x.example/a\n2. Setup\n   https://x.example/b")
        XCTAssertNil(SessionStore.webSearchResultText("plain output"))
    }

    func testRolloutMcpOutputUnwrapsContentBlocks() {
        let raw = "Wall time: 3.6297 seconds\nOutput:\n[{\"type\":\"text\",\"text\":\"hit A\"}]"
        XCTAssertEqual(SessionStore.mcpResultText(raw), "hit A")
    }

    func testRolloutShellOutputIsNotMistakenForContentBlocks() {
        let raw = "Process exited with code 0\nOutput:\n[{\"name\":\"x\"}]"
        XCTAssertNil(SessionStore.mcpResultText(raw), "普通命令吐的 JSON 数组保持原文")
        XCTAssertNil(SessionStore.mcpResultText("plain text, no marker"))
    }

    func testStepSnapshotSkipsNonToolItems() {
        for type in ["reasoning", "plan", "agentMessage", "contextCompaction"] {
            XCTAssertNil(AppServerBridge.stepSnapshot(forItem: ["type": type, "id": "x"],
                                                      completed: true),
                         "\(type) 不是处理步骤")
        }
    }

    // MARK: - VM 生命周期(ScriptedBridge)

    private struct ScriptedBridge: AgentBridge {
        let events: [AgentEvent]
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    private func runTurn(_ events: [AgentEvent]) async throws -> ChatMessage {
        let vm = IslandViewModel()
        vm.agent = ScriptedBridge(events: events)
        let chat = vm.activeChat
        vm.input = "问"
        vm.submit()
        for _ in 0..<300 where chat.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.isBusy)
        let reply = try XCTUnwrap(chat.messages.last)
        return reply
    }

    /// yield 完脚本事件后不 finish —— turn 仍在飞,供「用户点停止」路径使用。
    private final class HangingBridge: AgentBridge, @unchecked Sendable {
        let events: [AgentEvent]
        let started: XCTestExpectation
        init(events: [AgentEvent], started: XCTestExpectation) {
            self.events = events
            self.started = started
        }
        func reply(to message: String) -> AsyncStream<AgentEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                started.fulfill()
            }
        }
    }

    /// 跑到中途由用户中止(`cancel`),返回中止后的气泡。
    private func runThenCancel(_ events: [AgentEvent]) async throws -> ChatMessage {
        let started = expectation(description: "turn started")
        let vm = IslandViewModel()
        vm.agent = HangingBridge(events: events, started: started)
        let chat = vm.activeChat
        vm.input = "问"
        vm.submit()
        await fulfillment(of: [started], timeout: 5)
        for _ in 0..<40 { try await Task.sleep(nanoseconds: 10_000_000) }
        vm.cancel()
        for _ in 0..<40 where chat.isBusy { try await Task.sleep(nanoseconds: 10_000_000) }
        return try XCTUnwrap(chat.messages.last)
    }

    private func step(_ id: String, _ title: String,
                      state: AgentStep.State = .running) -> AgentStep {
        AgentStep(id: id, title: title, detail: nil, state: state, failureNote: nil)
    }

    func testLateCellBindingUpdatesOnlyTheOriginalStep() async throws {
        let reply = try await runTurn([
            .step(step("exec-child", "读取", state: .done)),
            .stepParent(child: "exec-child", parent: "script"),
            .token("完成"), .done, .token("迟到"), .done
        ])
        XCTAssertEqual(reply.steps.count, 1)
        XCTAssertEqual(reply.steps.first?.parentID, "script")
        XCTAssertEqual(reply.steps.first?.state, .done)
        XCTAssertEqual(reply.text, "完成")
    }

    /// 同 id 覆盖(running→done)+ 文字出来后水位盖过已档步骤 → 活动批清空。
    func testUpsertAndTextMark() async throws {
        var done = step("c1", "运行 pytest…"); done.state = .done
        let reply = try await runTurn([
            .step(step("c1", "运行 pytest…")), .step(done), .token("答案"), .done,
        ])
        XCTAssertEqual(reply.steps.count, 1, "同 id 覆盖,不重复入档")
        XCTAssertEqual(reply.steps.first?.state, .done)
        XCTAssertEqual(reply.stepsTextMark, 1)
        XCTAssertTrue(reply.liveSteps.isEmpty, "文字已出 → 当前 circle 活动批为空")
    }

    /// 第二 circle:正文之后再来的步骤进新批;turn 收尾把 running 归敛为 done。
    func testSecondCircleBatchAndFinalize() async throws {
        let reply = try await runTurn([
            .step(step("a", "读取文件…", state: .done)),
            .token("第一段说明"),
            .step(step("b", "编辑文件…")),          // running,直到流结束也没等到终态
            .done,
        ])
        XCTAssertEqual(reply.stepsTextMark, 1, "水位只盖住第一 circle")
        XCTAssertEqual(reply.steps.count, 2)
        XCTAssertEqual(reply.steps.last?.state, .done, "收尾把 running 步骤收敛,树里不留永转圈")
    }

    /// 与报错卡共存:报错不清步骤,正文照旧,报错挂在报错卡上。
    func testStepsSurviveErrorCard() async throws {
        let reply = try await runTurn([
            .step(step("a", "运行 curl…")), .token("半截"), .error("网关断流"), .done,
        ])
        XCTAssertEqual(reply.text, "半截")
        XCTAssertEqual(reply.turnError?.raw, "网关断流")
        XCTAssertEqual(reply.steps.count, 1)
        XCTAssertEqual(reply.steps.first?.state, .done)
    }

    /// 一个字都没出就中止:步骤仍在档(UI 直接铺树),水位保持 0。
    func testAbortBeforeAnyTextKeepsSteps() async throws {
        let reply = try await runTurn([.step(step("a", "联网搜索…")), .done])
        XCTAssertEqual(reply.text, "")
        XCTAssertEqual(reply.steps.count, 1)
        XCTAssertEqual(reply.stepsTextMark, 0)
    }

    /// 用户点停止:已入档步骤全留,且在飞的那条收敛为 done(树里不留永转的圈)。
    /// 中止路径先翻代际,streamTask 尾部的收敛不会再跑,收敛只能由 cancel 自己做。
    func testUserCancelKeepsStepsAndFinalizes() async throws {
        let reply = try await runThenCancel([
            .step(step("a", "联网搜索…", state: .done)),
            .step(step("b", "运行 pytest…")),
        ])
        XCTAssertEqual(reply.steps.map(\.id), ["a", "b"], "中止后步骤全留在档")
        XCTAssertFalse(reply.isStreaming, "退出流式,气泡才铺步骤树")
        XCTAssertFalse(reply.steps.contains { $0.state == .running })
    }

    /// 已出正文后被停止:同样收敛,水位停在正文出现时的档位。
    func testUserCancelAfterTextFinalizes() async throws {
        let reply = try await runThenCancel([
            .step(step("a", "读取文件…", state: .done)),
            .token("先说一句"),
            .step(step("b", "编辑文件…")),
        ])
        XCTAssertEqual(reply.text, "先说一句")
        XCTAssertEqual(reply.stepsTextMark, 1)
        XCTAssertFalse(reply.steps.contains { $0.state == .running })
    }

    // MARK: - 多段:封板段 + 流式尾巴

    /// 段1封板后正文继续流式;步骤统一按事件顺序入档(树挂整条回复最底部)。
    func testMultiSegmentSealedAndTail() async throws {
        let reply = try await runTurn([
            .step(step("a", "读取文件…", state: .done)),
            .token("第一段"), .segmentSealed("第一段"),
            .step(step("b", "编辑文件…")),
            .token("\n\n第二段还在写"),
            .done,
        ])
        XCTAssertEqual(reply.sealedSegments, ["第一段"])
        XCTAssertTrue(reply.segmentsAligned)
        XCTAssertEqual(reply.streamingTail, "第二段还在写", "尾巴剥掉封板前缀与分隔符")
        XCTAssertEqual(reply.steps.map(\.id), ["a", "b"], "两段间的步骤仍按事件顺序全量入档")
    }

    /// 封板文本与流式正文错位(理论不可达)→ 兜底:整条正文单块显示,不错切。
    func testStreamingTailFallbackWhenPrefixMismatch() async throws {
        let reply = try await runTurn([.token("正文A"), .segmentSealed("别的"), .done])
        XCTAssertFalse(reply.segmentsAligned)
        XCTAssertEqual(reply.streamingTail, "正文A", "前缀对不上时整条当尾巴,渲染退回单块")
    }

    /// 封板之后报错:封板段不受污染,正文不多出尾巴,报错在报错卡上。
    func testErrorAfterSealLeavesSegmentsClean() async throws {
        let reply = try await runTurn([
            .token("一段"), .segmentSealed("一段"), .error("网关断流"), .done,
        ])
        XCTAssertEqual(reply.sealedSegments, ["一段"])
        XCTAssertEqual(reply.streamingTail, "")
        XCTAssertEqual(reply.text, "一段")
        XCTAssertEqual(reply.turnError?.raw, "网关断流")
    }

    // MARK: - 端到端(真实 AppServerBridge + 假内核):item 生命周期 → 步骤档案

    func testRealBridgeStepLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-steps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("server.sh")
        try TestAppServer.writeStepTurn(at: server)

        let vm = IslandViewModel()
        vm.agent = AppServerBridge(config: TestAppServer.config(binaryURL: server, root: root))
        defer { vm.center.shutdownAllSessions() }
        let chat = vm.activeChat
        vm.input = "跑一下"
        vm.submit()
        for _ in 0..<500 where chat.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.isBusy)
        let reply = try XCTUnwrap(chat.messages.last)

        XCTAssertEqual(reply.text, "结论如下")
        XCTAssertEqual(reply.steps.map(\.id), ["cmd-1", "ws-1"], "事件顺序入档,started 行被完成行覆盖")
        XCTAssertEqual(reply.steps.first?.title, "运行 pytest…")
        XCTAssertEqual(reply.steps.first?.detail, "pytest -q")
        XCTAssertEqual(reply.steps.first?.state, .done)
        XCTAssertEqual(reply.steps.last?.detail, "swift nstextview")
        XCTAssertEqual(reply.stepsTextMark, 2, "正文在两步之后出现 → 活动批清空")
        XCTAssertTrue(reply.liveSteps.isEmpty)
    }

    /// 端到端多段:工具A→正文1封板→工具B→正文2,验证封板序列/步骤全量/尾巴清空。
    func testRealBridgeMultiCircleTurn() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-multicircle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = root.appendingPathComponent("server.sh")
        try TestAppServer.writeMultiCircleTurn(at: server)

        let vm = IslandViewModel()
        vm.agent = AppServerBridge(config: TestAppServer.config(binaryURL: server, root: root))
        defer { vm.center.shutdownAllSessions() }
        let chat = vm.activeChat
        vm.input = "查一下"
        vm.submit()
        for _ in 0..<500 where chat.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(chat.isBusy)
        let reply = try XCTUnwrap(chat.messages.last)

        XCTAssertEqual(reply.text, "先看结论\n\n补充说明")
        XCTAssertEqual(reply.sealedSegments, ["先看结论", "补充说明"], "两段正文均封板")
        XCTAssertTrue(reply.streamingTail.isEmpty, "全部封板后尾巴为空")
        XCTAssertEqual(reply.steps.map(\.id), ["cmd-1", "ws-1"], "段间步骤全量入档,顺序即事件顺序")
    }

    // MARK: - resume 步骤持久化:rollout response_item → SessionMessage.steps

    private func writeRollout(_ lines: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-rollout-steps-\(UUID().uuidString).jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testComputerHistoryFormatsScriptArguments() throws {
        let parent = AppServerBridge.execParentStep(callID: "p", source:
            #"await tools.computer({action:"click", app:"Editor"}); await tools.read({})"#, state: .done)
        let step = try XCTUnwrap(SessionStore.execChildSteps(parent: parent).first)
        let input = StepViewerView.inputText(for: step)
        XCTAssertTrue(input.hasPrefix("tools.computer\n"))
        XCTAssertTrue(input.contains("click"))
        XCTAssertTrue(input.contains("Editor"))
    }

    func testComputerInputPreservesShellAndScriptText() throws {
        let args = ["action": "type_text", "app": "Terminal", "text": "zsh -lc 'ls' && tools.computer()"]
        var step = AgentStep(id: "a", title: "输入", detail: nil, state: .done, failureNote: nil,
                             raw: String(decoding: try JSONEncoder().encode(args), as: UTF8.self), kind: .computer)
        let shown = StepViewerView.inputText(for: step)
        XCTAssertTrue(shown.contains("\n"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(shown.utf8)), args)
        step.raw = #"{"action":"type_text","text":"zsh -lc 'ls'"#
        XCTAssertEqual(StepViewerView.inputText(for: step), step.raw)
        step.raw = "zsh -lc 'ls'"
        XCTAssertEqual(StepViewerView.inputText(for: step), step.raw)
    }

    func testComputerForkRebindsOnlyCopiedSourceImages() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func shot(_ thread: String) throws -> URL {
            let dir = root.appendingPathComponent("rollout-\(thread).computer")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let image = dir.appendingPathComponent("state.jpg")
            try Data(thread.utf8).write(to: image)
            return image
        }
        func reply(_ image: URL) -> ChatMessage {
            let step = AgentStep(id: "s", title: "读取状态", detail: nil, state: .done,
                                 failureNote: nil, imagePath: image.path, kind: .computer)
            return ChatMessage(role: .assistant, text: "查看", imagePaths: [image.path, "other"], steps: [step])
        }
        let old = try shot("old"), current = try shot("current")
        let older = reply(old), active = reply(current)
        let fork = root.appendingPathComponent("rollout-copy.jsonl")
        ComputerStepHistory.rebind([older, active], from: "current", to: fork)
        XCTAssertEqual(active.imagePaths, [current.path, "other"])
        XCTAssertEqual(active.steps.first?.imagePath, current.path)
        let copied = try shot("copy")
        ComputerStepHistory.rebind([older, active], from: "current", to: fork)
        XCTAssertEqual(older.imagePaths, [old.path, "other"])
        XCTAssertEqual(older.steps.first?.imagePath, old.path)
        XCTAssertEqual(active.imagePaths, [copied.path, "other"])
        XCTAssertEqual(active.steps.first?.imagePath, copied.path)
    }

    func testComputerHistoryRestoresActionsAndImagesByTurnAndCall() throws {
        let url = try writeRollout([
            #"{"type":"session_meta","payload":{"id":"thread"}}"#,
            String(repeating: " ", count: TranscriptTail.threshold),
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"first"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"查看"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"开始"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"for (let i=0;i<2;i++) await tools.computer({action:'click'}); await tools.computer({action:'get_app_state'})","call_id":"script"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"script","output":"script result"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"完成"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete"}}"#,
            #"{"type":"event_msg","payload":{"type":"task_started","turn_id":"second"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"再看"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"computer","arguments":"{}","call_id":"script"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"script","output":"outer"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"第二轮"}}"#
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let dir = ComputerStepHistory.directory(for: url)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shot = dir.appendingPathComponent("state.jpg")
        try Data().write(to: shot)
        func row(_ id: String, direct: Bool = false) throws -> String {
            var event: [String: Any] = [
                "kind": "step", "thread": "thread", "ownerId": "script", "stepId": id,
                "completedAtMs": 2000, "durationMs": 842, "ok": id != "fail",
                "action": id == "read" ? "get_app_state" : "click", "input": "{}", "output": id
            ]
            if !direct { event["cell"] = "cell" }
            event["imagePath"] = shot.lastPathComponent
            event["inlineImage"] = id == "read"
            return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
        }
        try [row("fail"), row("retry"), row("read"), "{"].joined(separator: "\n")
            .write(to: dir.appendingPathComponent("first.steps"), atomically: true, encoding: .utf8)
        try row("direct", direct: true).write(to: dir.appendingPathComponent("second.steps"), atomically: true, encoding: .utf8)
        let replies = SessionStore.transcript(of: url).filter { $0.role == .assistant }
        let first = try XCTUnwrap(replies.first)
        XCTAssertEqual(first.steps.map(\.id), ["script", "fail", "retry", "read"])
        XCTAssertEqual(first.segmentStepMarks, [0, 4])
        XCTAssertEqual(first.steps.dropFirst().map(\.parentID), ["script", "script", "script"])
        XCTAssertEqual(first.steps.dropFirst().first?.state, .failed)
        XCTAssertEqual(first.steps.last?.duration, 0.842)
        XCTAssertEqual(try XCTUnwrap(first.steps.last?.startedAt).timeIntervalSince1970, 1.158, accuracy: 0.001)
        XCTAssertEqual(first.imagePaths, [shot.path])
        XCTAssertEqual(replies.last?.steps.map(\.id), ["direct"])
        XCTAssertEqual(replies.last?.steps.first?.output, "direct")
        XCTAssertNil(replies.last?.steps.first?.parentID)
        XCTAssertEqual(replies.last?.steps.first?.imagePath, shot.path)
        XCTAssertEqual(replies.last?.imagePaths, [])
        let tail = try XCTUnwrap(TranscriptTail.recentTurns(of: url, minimum: 1))
        XCTAssertEqual(tail.filter { $0.role == .assistant }.map(\.steps), replies.map(\.steps))
        try FileManager.default.removeItem(at: shot)
        let restored = ComputerStepHistory.read(thread: "thread", turn: "first", rollout: url)["script"]?.last
        XCTAssertNil(restored?.imagePath)
        XCTAssertEqual(restored?.output, "read")
        try ComputerStepHistory.remove(for: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// 命令成功/失败 + 网页搜索:标题词表与实时一致,失败取输出尾行,步骤挂在该轮消息上。
    func testTranscriptRebuildsStepsFromRollout() throws {
        let url = try writeRollout([
            #"{"type":"event_msg","payload":{"type":"user_message","message":"跑一下测试"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"pytest -q\"}","call_id":"c1"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"Chunk ID: x\nWall time: 1.0\nProcess exited with code 1\nOutput:\n....\n2 failed, 43 passed"}}"#,
            #"{"type":"response_item","payload":{"type":"web_search_call","status":"completed","action":{"type":"search","query":"pytest flaky"}}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"结论如下"}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.count, 2)
        let reply = messages[1]
        XCTAssertEqual(reply.text, "结论如下")
        XCTAssertEqual(reply.steps.map(\.title), ["运行 pytest…", "联网搜索 “pytest flaky”…"])
        XCTAssertEqual(reply.steps.first?.detail, "pytest -q")
        XCTAssertEqual(reply.steps.first?.state, .failed)
        XCTAssertEqual(reply.steps.first?.failureNote, "2 failed, 43 passed", "失败原因取输出尾行")
        XCTAssertEqual(reply.steps.last?.detail, "pytest flaky，检索来源：模型自带搜索")
        XCTAssertEqual(reply.steps.last?.state, .done)
    }

    /// apply_patch(custom_tool_call)+ 被拒命令 + 非步骤调用(update_plan)的裁定。
    func testTranscriptPatchRejectionAndNonSteps() throws {
        let patch = "*** Begin Patch\\n*** Update File: /repo/rollup.py\\n+new\\n+more\\n-old\\n*** End Patch"
        let url = try writeRollout([
            #"{"type":"event_msg","payload":{"type":"user_message","message":"改一下"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"p1","input":"\#(patch)"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"p1","output":"Exit code: 1\nOutput:\npatch context mismatch"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"rm -rf /tmp/x\"}","call_id":"c2"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"c2","output":"exec command rejected by user"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"update_plan","arguments":"{}","call_id":"u1"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"没改成"}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let reply = try XCTUnwrap(SessionStore.transcript(of: url).last)
        XCTAssertEqual(reply.steps.count, 2, "update_plan 不算步骤")
        XCTAssertEqual(reply.steps[0].title, "编辑文件…")
        XCTAssertEqual(reply.steps[0].detail, "rollup.py +2 −1")
        XCTAssertEqual(reply.steps[0].state, .failed)
        XCTAssertEqual(reply.steps[0].failureNote, "补丁未能应用")
        XCTAssertEqual(reply.steps[1].state, .failed)
        XCTAssertEqual(reply.steps[1].failureNote, "未获批准")
    }

    /// 一个字没出 turn 就收场:步骤落成独立的纯步骤消息;下一轮的步骤不串档。
    func testTranscriptStepsOnlyTurnAndIsolation() throws {
        let url = try writeRollout([
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第一问"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","arguments":"{\"cmd\":\"ls\"}","call_id":"c1"}}"#,
            #"{"type":"event_msg","payload":{"type":"user_message","message":"第二问"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"fetch_openai_doc","arguments":"{}","call_id":"m1"}}"#,
            #"{"type":"event_msg","payload":{"type":"agent_message","message":"答二"}}"#,
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[1].role, .assistant)
        XCTAssertEqual(messages[1].text, "", "中止轮:过程即全部内容")
        XCTAssertEqual(messages[1].steps.map(\.title), ["运行 ls…"])
        XCTAssertEqual(messages[1].feedbackIntent, "第一问")
        XCTAssertEqual(messages[3].steps.map(\.title), ["调用 fetch_openai_doc…"])
    }
}
