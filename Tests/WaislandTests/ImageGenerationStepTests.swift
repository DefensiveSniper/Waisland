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

    func testGeneratedTileCopiesCompletedImageAtFullSize() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("原内容", forType: .string)
        let tile = GeneratedImageTileNSView(item: .init(id: "ig", phase: .generating))
        XCTAssertNil(tile.copyImageItem(pasteboard: board))
        let path = try writePNG(width: 512, height: 320)
        tile.update(to: .init(id: "ig", phase: .completed(path: path)))
        let item = try XCTUnwrap(tile.copyImageItem(pasteboard: board))
        XCTAssertEqual(item.title, "复制图片")
        XCTAssertEqual(board.string(forType: .string), "原内容")
        tile.update(to: .init(id: "ig", phase: .generating))
        XCTAssertNil(tile.copyImageItem(pasteboard: board))
        item.action()
        let image = try XCTUnwrap(NSImage(pasteboard: board))
        let rep = try XCTUnwrap(image.representations.first)
        XCTAssertEqual(rep.pixelsWide, 512)
        XCTAssertEqual(rep.pixelsHigh, 320)
        XCTAssertNil(board.availableType(from: [.string, .fileURL]))
        tile.update(to: .init(id: "ig", phase: .completed(path: scratch.appendingPathComponent("missing.png").path)))
        XCTAssertNil(tile.copyImageItem(pasteboard: board))
    }

    func testDesktopPreviewNavigatesOnlyTheSelectedTurn() throws {
        let generated = try writePNG(width: 16, height: 10)
        let source = scratch.appendingPathComponent("input.png")
        let other = scratch.appendingPathComponent("other.png")
        for url in [source, other] { try FileManager.default.copyItem(atPath: generated, toPath: url.path) }
        let previous = ChatMessage(role: .user, text: "", imagePaths: [other.path])
        let user = ChatMessage(role: .user, text: "", imagePaths: [source.path])
        let assistant = ChatMessage(role: .assistant, text: "", imagePaths: [generated, source.path],
                                    filePaths: [scratch.appendingPathComponent("missing.png").path, "notes.md"])
        assistant.steps = [try liveStep(path: generated)]
        let turns = TranscriptTurn.lookup(in: [previous, user, assistant])
        let urls = try XCTUnwrap(turns[assistant.id]?.previewURLs)
        XCTAssertEqual(urls, turns[user.id]?.previewURLs)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["input.png", "ig_test.png", "input.png", "missing.png"])
        let navigation = DesktopNavigation()
        let selected = URL(fileURLWithPath: generated)
        let preview = DesktopImagePreview(urls: urls, selected: selected, image: try XCTUnwrap(ImageCache.image(at: selected)))
        navigation.imagePreview = preview
        XCTAssertTrue(navigation.isModalOpen)
        XCTAssertEqual(preview.items.map { $0.url.path }, [source.path, generated])
        XCTAssertEqual(preview.index, 1)

        func key(_ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            return navigation.handleImagePreviewKey(event)
        }
        XCTAssertFalse(try key(123, flags: .command))
        XCTAssertTrue(try key(124))
        XCTAssertEqual(preview.index, 1)
        preview.setZoom(2)
        XCTAssertTrue(try key(123))
        XCTAssertEqual(preview.zoom, 1)
        XCTAssertTrue(try key(123))
        XCTAssertEqual(preview.index, 0)
        XCTAssertTrue(try key(124))
        XCTAssertEqual(preview.index, 1)
        XCTAssertTrue(try key(53))
        XCTAssertFalse(navigation.isModalOpen)
        XCTAssertFalse(try key(123))
    }

    func testPreviewUsesPhysicalPixelsAndKeepsZoomAnchored() throws {
        let url = URL(fileURLWithPath: try writePNG(width: 800, height: 600))
        let image = try XCTUnwrap(NSImage(contentsOf: url))
        image.size = NSSize(width: 200, height: 150)
        let preview = DesktopImagePreview(urls: [url], selected: url, image: image)
        let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 2), CGRect(x: 100, y: 50, width: 400, height: 300))
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 1), CGRect(x: -100, y: -100, width: 800, height: 600))
        preview.setZoom(2, anchor: CGPoint(x: 50, y: 20))
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 1), CGRect(x: -550, y: -420, width: 1600, height: 1200))
        preview.pan(by: CGSize(width: 3000, height: 3000))
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 1).origin, .zero)
        preview.pan(by: CGSize(width: -10, height: -20))
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 1).origin, CGPoint(x: -10, y: -20))
        preview.resetZoom()
        XCTAssertEqual(preview.imageFrame(in: bounds, displayScale: 1).origin, CGPoint(x: -100, y: -100))
    }

    func testPreviewPinchZoomIgnoresScrollAndSupportsClick() throws {
        let url = URL(fileURLWithPath: try writePNG(width: 300, height: 200))
        let preview = DesktopImagePreview(urls: [url], selected: url, image: try XCTUnwrap(NSImage(contentsOf: url)))
        var closed = false
        let canvas = ImageCanvasView(preview: preview) { closed = true }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                             styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = canvas
        func scroll(_ amount: Int32) throws {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                               wheel1: amount, wheel2: 0, wheel3: 0))
            canvas.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        }
        try scroll(60)
        XCTAssertEqual(preview.zoom, 1)
        try scroll(-120)
        XCTAssertEqual(preview.zoom, 1)

        final class PinchEvent: NSEvent {
            var delta: CGFloat = 0
            override var magnification: CGFloat { delta }
            override var locationInWindow: NSPoint { NSPoint(x: 300, y: 200) }
        }
        let pinch = PinchEvent()
        pinch.delta = 0.25
        canvas.magnify(with: pinch)
        XCTAssertEqual(preview.zoom, 1.25)
        pinch.delta = -0.4
        canvas.magnify(with: pinch)
        XCTAssertEqual(preview.zoom, 0.75, accuracy: 0.001)
        preview.resetZoom()
        func click(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
                if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
            }
        }
        try click(NSPoint(x: 300, y: 200))
        XCTAssertEqual(preview.zoom, 2)
        try click(NSPoint(x: 300, y: 200))
        XCTAssertEqual(preview.zoom, 1)
        XCTAssertFalse(closed)
        try click(NSPoint(x: 10, y: 10))
        XCTAssertTrue(closed)
    }

    func testDesktopMessageThumbnailAndGeneratedTileOpenTheSameGallery() throws {
        let generated = try writePNG(width: 32, height: 20)
        let source = scratch.appendingPathComponent("input.png")
        try FileManager.default.copyItem(atPath: generated, toPath: source.path)
        let assistant = ChatMessage(role: .assistant, text: "完成", imagePaths: [generated])
        assistant.steps = [try liveStep(path: generated)]
        let center = SessionCenter(botCluster: BotCluster(directory: scratch))
        center.mainChat.messages = [ChatMessage(role: .user, text: "编辑", imagePaths: [source.path]), assistant]
        let navigation = DesktopNavigation()
        let controller = DesktopWindowViewController(surface: SurfaceState(center: center), navigation: navigation,
                                                      openInIsland: { _ in })
        let window = MainWindow.make(contentViewController: controller)
        SnapshotRenderer.hideFromScreen(window)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        controller.content.layoutSubtreeIfNeeded()

        func find(_ type: NSView.Type, in view: NSView) -> NSView? {
            if view.isKind(of: type) { return view }
            for child in view.subviews {
                if let match = find(type, in: child) { return match }
            }
            return nil
        }
        for (i, type) in [AttachmentThumbNSView.self, GeneratedImageTileNSView.self].enumerated() {
            let view = try XCTUnwrap(find(type, in: controller.content))
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            view.mouseUp(with: event)
            XCTAssertEqual(navigation.imagePreview?.items.map { $0.url.path }, [source.path, generated])
            XCTAssertEqual(navigation.imagePreview?.index, i)
            navigation.imagePreview = nil
        }
    }

    func testDesktopDraftPreviewUsesOnlyTheDraftAndLeavesIslandClicksAlone() throws {
        let url = URL(fileURLWithPath: try writePNG(width: 20, height: 10))
        let second = scratch.appendingPathComponent("second.png")
        try FileManager.default.copyItem(at: url, to: second)
        let center = SessionCenter(botCluster: BotCluster(directory: scratch))
        let navigation = DesktopNavigation()
        let controller = DesktopWindowViewController(surface: SurfaceState(center: center), navigation: navigation,
                                                      openInIsland: { _ in })
        let window = MainWindow.make(contentViewController: controller)
        defer { window.orderOut(nil) }
        let strip = ComposerAttachmentStripNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 50))
        controller.content.addSubview(strip)
        strip.configure(attachments: [Attachment(url: url), Attachment(url: second)])
        let thumb = try XCTUnwrap(strip.subviews.compactMap { $0 as? NSScrollView }.first?
            .documentView?.subviews.last as? AttachmentThumbNSView)
        let image = try XCTUnwrap(ImageCache.image(at: second))
        XCTAssertTrue(DesktopImagePreview.present(from: thumb, url: second, image: image))
        XCTAssertEqual(navigation.imagePreview?.items.count, 2)
        XCTAssertEqual(navigation.imagePreview?.index, 1)
        navigation.imagePreview = nil
        let island = NSPanel()
        island.contentView = strip
        XCTAssertFalse(DesktopImagePreview.present(from: thumb, url: second, image: image))
        XCTAssertNil(navigation.imagePreview)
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
