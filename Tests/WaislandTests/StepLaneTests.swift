import AppKit
import XCTest
@testable import Waisland

/// 按 circle 分批的内联步骤车道:切分口径、复制语义、条目挂载与几何。
/// 核心承诺 = 条目内联在正文段之间,但整条回复仍是**同一个选择域**。
@MainActor
final class StepLaneTests: XCTestCase {
    private let width: CGFloat = 400

    private func step(_ id: String, _ title: String,
                      state: AgentStep.State = .done) -> AgentStep {
        AgentStep(id: id, title: title, detail: nil, state: state, failureNote: nil)
    }

    private func message(steps: [AgentStep], sealed: [String], marks: [Int]) -> ChatMessage {
        ChatMessage(role: .assistant, text: sealed.joined(separator: "\n\n"),
                    steps: steps, sealedSegments: sealed, segmentStepMarks: marks)
    }

    // MARK: 分批切分

    /// 水位把步骤切成「段之前那一批」;末批留给尾巴段。
    func testBatchesSplitByMarks() {
        let m = message(steps: [step("a", "读取文件"), step("b", "运行 pytest"),
                                step("c", "编辑文件"), step("d", "联网搜索")],
                        sealed: ["第一段", "第二段"], marks: [2, 3])

        XCTAssertEqual(m.stepBatches.map { $0.map(\.id) }, [["a", "b"], ["c"]])
        XCTAssertEqual(m.trailingBatch.map(\.id), ["d"], "末批 = 末段封板之后新起的")
    }

    /// 水位越界/倒序(理论不可达)一律钳回合法区间,不越界崩。
    func testBatchesClampBogusMarks() {
        let m = message(steps: [step("a", "读取文件")],
                        sealed: ["段一", "段二"], marks: [99, 0])

        XCTAssertEqual(m.stepBatches.map { $0.map(\.id) }, [["a"], []])
        XCTAssertTrue(m.trailingBatch.isEmpty)
    }

    /// 封板即钉水位:两段之间跑的步骤归到第二段的车道。
    func testSealRecordsWatermark() {
        let m = ChatMessage(role: .assistant, text: "")
        m.steps = [step("a", "读取文件")]
        m.sealedSegments = ["第一段"]
        m.segmentStepMarks = [1]
        m.steps.append(step("b", "编辑文件"))
        m.sealedSegments.append("第二段")
        m.segmentStepMarks.append(m.steps.count)

        XCTAssertEqual(m.stepBatches.map { $0.map(\.id) }, [["a"], ["b"]])
    }

    // MARK: 组装与复制语义

    /// 车道排在它对应正文段之前(工具先跑、文字后出);空批不占车道。
    func testItemsInterleaveLaneBeforeSegment() {
        let batches = [ArraySlice([step("a", "读取文件")]), ArraySlice([AgentStep]())]
        let items = SegmentedReplyView.items(sealed: ["第一段", "第二段"],
                                             batches: batches, expanded: [])

        guard case .lane(let spec) = items.first else { return XCTFail("首项应是车道") }
        XCTAssertEqual(spec.laneIndex, 0)
        XCTAssertEqual(items.count, 3, "空批那段不插车道")
        if case .text(let t) = items[1] { XCTAssertEqual(t, "第一段") } else { XCTFail("车道后接正文段") }
    }

    /// ★ 单一选择域:车道内联在段之间,但复制只带走正文 —— 占位行被剔除。
    func testLaneIsExcludedFromCopy() {
        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        let spec = MarkdownStepLaneSpec(laneIndex: 0, steps: [step("a", "读取文件")],
                                        expanded: false)
        _ = composer.update(storage: storage,
                            stable: [.lane(spec), .text("第一段")], tail: "第二段",
                            cacheResult: true, width: width)

        let copied = SelectableMarkdownTextView.plainText(
            from: storage, in: NSRange(location: 0, length: storage.length))

        XCTAssertEqual(copied, "第一段\n第二段\n", "车道不进复制正文")
        XCTAssertFalse(copied.contains("读取文件"))
    }

    /// 展开态翻转改变占位行高度 → storage 必须重组(条目要更多垂直空间)。
    func testExpandingLaneGrowsPlaceholder() {
        let steps = [step("a", "读取文件"), step("b", "运行 pytest")]
        let collapsed = MarkdownStepLaneSpec(laneIndex: 0, steps: steps, expanded: false)
        let expanded = MarkdownStepLaneSpec(laneIndex: 0, steps: steps, expanded: true)

        XCTAssertGreaterThan(expanded.height, collapsed.height)
        XCTAssertFalse(collapsed.isEqual(expanded), "展开态参与相等性,否则不会触发重组")

        let storage = NSTextStorage()
        let composer = MarkdownSegmentComposer()
        _ = composer.update(storage: storage, stable: [.lane(collapsed), .text("段")],
                            tail: "", cacheResult: true, width: width)
        let again = composer.update(storage: storage, stable: [.lane(expanded), .text("段")],
                                    tail: "", cacheResult: true, width: width)

        XCTAssertNotNil(again, "展开翻转要真的重组 storage")
    }

    // MARK: 条目挂载与几何

    /// 每条车道挂一个条目子视图,且落在占位行的位置上。
    func testOverlayMountsRowPerLane() {
        let tv = SelectableMarkdownTextView()
        tv.frame = NSRect(x: 0, y: 0, width: width, height: 0)
        tv.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        guard let storage = tv.textStorage else { return XCTFail("TextKit 文本栈未初始化") }
        let composer = MarkdownSegmentComposer()
        let a = MarkdownStepLaneSpec(laneIndex: 0, steps: [step("a", "读取文件")], expanded: false)
        let b = MarkdownStepLaneSpec(laneIndex: 1, steps: [step("b", "编辑文件")], expanded: false)
        _ = composer.update(storage: storage,
                            stable: [.lane(a), .text("第一段"), .lane(b), .text("第二段")],
                            tail: "", cacheResult: true, width: width)

        var toggled: Int?
        tv.refreshStepLanes(onToggle: { toggled = $0 })

        XCTAssertEqual(tv.stepLaneCount, 2)
        XCTAssertNil(toggled, "仅挂载不应触发回调")
    }

    // MARK: 长时进程的轮询不算步骤

    /// ★ 空 chars 的 write_stdin = 纯轮询(等进程吐输出),一次安装能来几十次,
    /// 铺出来全是无信息的「执行命令」;不成行。
    func testPollingWriteStdinIsNotAStep() {
        let args: [String: Any] = ["session_id": 92965, "chars": "",
                                   "yield_time_ms": 30000]
        XCTAssertNil(SessionStore.rolloutStep(id: "c1", name: "write_stdin",
                                              args: args, rawInput: nil))
    }

    /// 真写入(Ctrl-C 这类控制字符)是模型的语义动作,成行且词形可读。
    func testRealWriteStdinBecomesReadableStep() {
        let made = SessionStore.rolloutStep(id: "c2", name: "write_stdin",
                                            args: ["session_id": 1, "chars": "\u{03}"],
                                            rawInput: nil)
        XCTAssertEqual(made?.step.title, "写入输入…")
        XCTAssertEqual(made?.step.detail, "Ctrl-C（中断）", "控制字符本身不可见,要给通名")
    }

    /// 实时链同口径:没有命令正文的执行 item 是轮询,不铺行。
    func testLiveCommandItemWithoutCommandIsSkipped() {
        let item: [String: Any] = ["type": "commandExecution", "id": "i1",
                                   "status": "completed", "command": ""]
        XCTAssertNil(AppServerBridge.stepSnapshot(forItem: item, completed: true))

        let real: [String: Any] = ["type": "commandExecution", "id": "i2",
                                   "status": "completed", "command": "pytest -q"]
        XCTAssertNotNil(AppServerBridge.stepSnapshot(forItem: real, completed: true))
    }

    /// exec_command 仍照常成行(轮询裁剪不能误伤真正启动命令的那一次)。
    func testExecCommandStillBecomesStep() {
        let made = SessionStore.rolloutStep(id: "c3", name: "exec_command",
                                            args: ["cmd": "pytest -q"], rawInput: nil)
        XCTAssertEqual(made?.step.title, "运行 pytest…")
    }

    // MARK: 详情窗要进程输出,不是运行时账目

    /// 元数据头(Chunk ID / Wall time / Process … / Original token count)剥掉,只留正文。
    func testExecOutputStripsMetadataHead() {
        let raw = """
            Chunk ID: 0114ce
            Wall time: 0.0000 seconds
            Process exited with code 0
            Original token count: 2822
            Output:
            hello
            world
            """
        XCTAssertEqual(AppServerBridge.execOutputBody(raw), "hello\nworld")
    }

    /// 正文里同形的 `Output:` 不当分界(只在头几行找);没有头则原样返回。
    func testExecOutputBodyIsSafeWithoutHead() {
        XCTAssertEqual(AppServerBridge.execOutputBody("纯输出\n没有头"), "纯输出\n没有头")
        let late = (1...9).map { "第\($0)行" }.joined(separator: "\n") + "\nOutput:\n尾巴"
        XCTAssertEqual(AppServerBridge.execOutputBody(late), late, "深处的 Output: 不是分界")
    }

    /// 长时进程:启动那次只报「进程已启动」,session id 是把后续块并回来的唯一关联键。
    func testRunningSessionIDParsed() {
        let started = """
            Chunk ID: ec7a31
            Wall time: 1.0019 seconds
            Process running with session ID 37961
            Original token count: 0
            Output:
            """
        XCTAssertEqual(AppServerBridge.runningSessionID(in: started), 37961)
        XCTAssertNil(AppServerBridge.runningSessionID(in:
            "Chunk ID: x\nProcess exited with code 0\nOutput:\n完事"), "非长时进程没有这行")
    }

    /// ★ 端到端:启动行 + 两块轮询 → 输出并回启动行,轮询自身不成行。
    func testPollingChunksMergeIntoLauncherStep() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-poll-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("rollout.jsonl")

        func line(_ o: [String: Any]) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
        }
        let rows = [
            line(["type": "event_msg", "payload": ["type": "user_message", "message": "装一下"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call", "name": "exec_command", "call_id": "c1",
                "arguments": "{\"cmd\":\"bash install.sh\"}"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call_output", "call_id": "c1",
                "output": "Chunk ID: a\nProcess running with session ID 42\nOutput:\n"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call", "name": "write_stdin", "call_id": "c2",
                "arguments": "{\"session_id\":42,\"chars\":\"\"}"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call_output", "call_id": "c2",
                "output": "Chunk ID: b\nOutput:\n正在下载…\n"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call", "name": "write_stdin", "call_id": "c3",
                "arguments": "{\"session_id\":42,\"chars\":\"\"}"]]),
            line(["type": "response_item", "payload": [
                "type": "function_call_output", "call_id": "c3",
                "output": "Chunk ID: c\nProcess exited with code 0\nOutput:\n安装完成\n"]]),
            line(["type": "event_msg", "payload": ["type": "agent_message", "message": "装好了"]]),
        ]
        try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let steps = SessionStore.transcript(of: url).flatMap(\.steps)
        XCTAssertEqual(steps.count, 1, "两次轮询都不成行,只留启动行")
        let out = steps.first?.output ?? ""
        XCTAssertTrue(out.contains("正在下载"), "轮询块并回启动行")
        XCTAssertTrue(out.contains("安装完成"))
        XCTAssertFalse(out.contains("Chunk ID"), "每块的元数据头都剥掉")
    }

    /// 缓入缓出曲线端点精确、严格单调。
    func testStepLaneMotionCurve() {
        XCTAssertEqual(StepLaneMotion.easeInOut(0), 0, accuracy: 1e-6)
        XCTAssertEqual(StepLaneMotion.easeInOut(1), 1, accuracy: 1e-6)
        var prev = 0.0
        for i in 1...20 {
            let y = StepLaneMotion.easeInOut(Double(i) / 20.0)
            XCTAssertGreaterThan(y, prev)
            prev = y
        }
        // cubic-bezier(0.4, 0, 0.2, 1) 中点应高于线性 0.5（缓入后加速再缓出）
        XCTAssertGreaterThan(StepLaneMotion.easeInOut(0.5), 0.7)
    }

    /// 减弱动态效果时展开进度直接到位，不启定时器。
    func testRevealModelRespectsReduceMotion() {
        let model = StepLaneRevealModel(expanded: false)
        XCTAssertEqual(model.progress, 0)
        model.animate(to: true, reduceMotion: true)
        XCTAssertEqual(model.progress, 1)
        model.animate(to: false, reduceMotion: true)
        XCTAssertEqual(model.progress, 0)
    }
}
