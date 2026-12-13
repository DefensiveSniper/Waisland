import AppKit
import XCTest
@testable import Waisland

/// 生成图像一步:实时链(imageGeneration item)与 resume 链(rollout 的两条记录)
/// 必须产出同一份步骤。详情窗的输入是改写后的提示词,输出是落盘文件而非 base64。
@MainActor
final class ImageGenerationStepTests: XCTestCase {
    private var scratch: URL!
    /// 长于行内上限且以引号收尾:同时锁「悬停有全文」与「输入原样不去壳」。
    private let prompt = "Edit the provided empty-room photo into an exuberantly overstuffed "
        + "creative laboratory, with a neon sign that reads \"WAI\""

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-imagegen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private func writePNG(width: Int, height: Int) throws -> String {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = scratch.appendingPathComponent("ig_test.png")
        try data.write(to: url)
        return url.path
    }

    private func writeRollout(_ records: [(String, [String: Any])]) throws -> URL {
        let lines = try records.map { type, payload in
            String(decoding: try JSONSerialization.data(
                withJSONObject: ["type": type, "payload": payload]), as: UTF8.self)
        }
        let url = scratch.appendingPathComponent("rollout.jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func liveStep(path: String) throws -> AgentStep {
        try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: [
            "type": "imageGeneration", "id": "ig_1", "status": "completed",
            "revisedPrompt": prompt, "result": "QUJDREVG", "savedPath": path,
        ], completed: true))
    }

    // MARK: - 实时链

    func testLiveSnapshotCarriesPromptAndSavedFile() throws {
        let path = try writePNG(width: 6, height: 4)
        let step = try liveStep(path: path)

        XCTAssertEqual(step.title, "生成图像…")
        XCTAssertEqual(step.state, .done)
        XCTAssertEqual(step.raw, prompt, "输入是改写后的提示词全文")
        XCTAssertEqual(step.detail, AppServerBridge.firstLineSummary(prompt))
        XCTAssertEqual(step.full, prompt, "行内被截断,悬停给全文")
        XCTAssertEqual(step.imagePath, path)
        let output = try XCTUnwrap(step.output)
        XCTAssertTrue(output.hasPrefix(path + "\n"), "输出首行是落盘路径")
        XCTAssertTrue(output.contains("6 × 4 像素"), "输出带像素尺寸")
        XCTAssertFalse(output.contains("QUJDREVG"), "base64 本体不进详情窗")
        XCTAssertEqual(StepViewerView.inputText(for: step), prompt, "结尾引号不被去壳剥掉")
    }

    func testLiveStartedSnapshotIsRunningWithoutOutput() throws {
        let step = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: [
            "type": "imageGeneration", "id": "ig_1", "status": "", "result": "",
        ], completed: false))
        XCTAssertEqual(step.state, .running)
        XCTAssertNil(step.output)
        XCTAssertNil(step.imagePath)
        XCTAssertNil(step.detail)
    }

    func testMissingFileStillShowsPath() {
        let gone = scratch.appendingPathComponent("gone.png").path
        let step = AppServerBridge.imageGenerationStep(
            id: "ig_1", status: "completed", revisedPrompt: prompt,
            savedPath: gone, completed: true)
        XCTAssertEqual(step.output, "\(gone)\n图片文件已不在本机")
    }

    // MARK: - resume 链

    /// rollout 里 end(带路径)先于 call(不带)落盘:合成一行,与实时快照逐字段一致,
    /// 生成的图回到回复气泡。
    func testResumeMatchesLiveAndRestoresImage() throws {
        let path = try writePNG(width: 6, height: 4)
        let url = try writeRollout([
            ("event_msg", ["type": "user_message", "message": "填满这个房间"]),
            ("event_msg", ["type": "image_generation_end", "call_id": "ig_1",
                           "status": "completed", "revised_prompt": prompt,
                           "result": "QUJDREVG", "saved_path": path]),
            ("response_item", ["type": "image_generation_call", "id": "ig_1",
                               "status": "completed", "revised_prompt": prompt,
                               "result": "QUJDREVG"]),
            ("event_msg", ["type": "agent_message", "message": "塞满了"]),
        ])

        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.count, 2)
        let reply = messages[1]
        XCTAssertEqual(reply.text, "塞满了")
        XCTAssertEqual(reply.imagePaths, [path], "生成的图恢复进气泡")
        XCTAssertEqual(reply.steps, [try liveStep(path: path)], "两条链同一份步骤")
    }

    /// 两条记录换个顺序也只成一行,路径照样补上。
    func testResumeCallBeforeEndStillMerges() throws {
        let path = try writePNG(width: 6, height: 4)
        let url = try writeRollout([
            ("event_msg", ["type": "user_message", "message": "画一张"]),
            ("response_item", ["type": "image_generation_call", "id": "ig_1",
                               "status": "completed", "revised_prompt": prompt,
                               "result": "QUJDREVG"]),
            ("event_msg", ["type": "image_generation_end", "call_id": "ig_1",
                           "status": "completed", "revised_prompt": prompt,
                           "result": "QUJDREVG", "saved_path": path]),
            ("event_msg", ["type": "agent_message", "message": "好了"]),
        ])

        let reply = try XCTUnwrap(SessionStore.transcript(of: url).last)
        XCTAssertEqual(reply.steps, [try liveStep(path: path)])
        XCTAssertEqual(reply.imagePaths, [path])
    }

    func testResumeFailedGenerationHasNoImage() throws {
        let url = try writeRollout([
            ("event_msg", ["type": "user_message", "message": "画一张"]),
            ("event_msg", ["type": "image_generation_end", "call_id": "ig_1",
                           "status": "failed", "result": ""]),
            ("response_item", ["type": "image_generation_call", "id": "ig_1",
                               "status": "failed", "result": ""]),
        ])

        let messages = SessionStore.transcript(of: url)
        XCTAssertEqual(messages.count, 2, "一个字没出:落成纯步骤消息")
        let reply = messages[1]
        XCTAssertTrue(reply.imagePaths.isEmpty)
        XCTAssertEqual(reply.steps.count, 1)
        XCTAssertEqual(reply.steps.first?.state, .failed)
        XCTAssertEqual(reply.steps.first?.failureNote, "图像没有生成出来")
        XCTAssertNil(reply.steps.first?.output)
    }

    // MARK: - 256×256 生图画框与普通 32pt 缩略图分流

    func testPartitionMediaRoutesLiveAndCompletedImageGenTo256TilesWithoutDuplicatingThumbs() throws {
        let generatedPath = try writePNG(width: 12, height: 8)
        let ordinaryPath = scratch.appendingPathComponent("ref.png").path
        let filePath = scratch.appendingPathComponent("notes.md").path

        let runningStep = try XCTUnwrap(AppServerBridge.stepSnapshot(forItem: [
            "type": "imageGeneration", "id": "ig_live", "status": "in_progress", "result": "",
        ], completed: false))
        XCTAssertTrue(runningStep.isImageGeneration)

        let liveMsg = ChatMessage(role: .assistant, text: "正在画…", isStreaming: true)
        liveMsg.steps = [runningStep]
        let livePartition = GeneratedImageMedia.partition(for: liveMsg)
        XCTAssertEqual(livePartition.tiles, [GeneratedImageTileItem(id: "ig_live", phase: .generating)])
        XCTAssertTrue(livePartition.attachments.isEmpty)

        // 完成后同 id 转入 .completed，不再落入普通 32pt 缩略图条；普通附图与文件仍保留。
        let doneStep = try liveStep(path: generatedPath)
        XCTAssertTrue(doneStep.isImageGeneration)
        let doneMsg = ChatMessage(
            role: .assistant, text: "画好了",
            imagePaths: [generatedPath, ordinaryPath], filePaths: [filePath],
            isStreaming: false
        )
        doneMsg.steps = [doneStep]
        let donePartition = GeneratedImageMedia.partition(for: doneMsg)
        XCTAssertEqual(donePartition.tiles, [GeneratedImageTileItem(id: "ig_1", phase: .completed(path: generatedPath))])
        XCTAssertEqual(donePartition.attachments.map { $0.path }, [ordinaryPath, filePath])

        // 失败且无落盘路径时不再展示等待格子。
        let failedMsg = ChatMessage(role: .assistant, text: "", isStreaming: true)
        failedMsg.steps = [AppServerBridge.imageGenerationStep(
            id: "ig_fail", status: "failed", revisedPrompt: nil, savedPath: nil, completed: true
        )]
        XCTAssertTrue(GeneratedImageMedia.partition(for: failedMsg).tiles.isEmpty)
    }

    func testGeneratedImageTilesPreferredSizeUses256SquareAndWraps() throws {
        let path = try writePNG(width: 16, height: 10)
        let container = GeneratedImageTilesNSView()
        container.configure(items: [GeneratedImageTileItem(id: "a", phase: .generating)])
        XCTAssertEqual(container.preferredSize(maxWidth: 600), NSSize(width: 256, height: 256))

        // 两张图在 600pt 宽度内并排（256 + 10 + 256 = 522），在 400pt 宽度内自动换行。
        container.configure(items: [
            GeneratedImageTileItem(id: "a", phase: .completed(path: path)),
            GeneratedImageTileItem(id: "b", phase: .generating),
        ])
        XCTAssertEqual(container.preferredSize(maxWidth: 600), NSSize(width: 522, height: 256))
        XCTAssertEqual(container.preferredSize(maxWidth: 400), NSSize(width: 256, height: 522))
    }
}
