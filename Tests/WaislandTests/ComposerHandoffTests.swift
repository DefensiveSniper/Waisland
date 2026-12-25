import AppKit
import XCTest
@testable import Waisland

private final class FileTreeTestWindow: NSWindow {
    var pointer = NSPoint.zero
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
}

@MainActor
final class ComposerHandoffTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let previous = KeychainStore.bypass
        KeychainStore.bypass = true
        addTeardownBlock { KeychainStore.bypass = previous }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func window() throws -> MainWindowController {
        let center = SessionCenter(botCluster: BotCluster(directory: try directory()))
        let policy = ActivationPolicyCoordinator(defaults: .standard, initial: .accessory) { _ in }
        return MainWindowController(center: center, island: IslandViewModel(center: center), policy: policy) { _ in }
    }

    private func side(_ surface: SurfaceState) -> ChatSession {
        let chat = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        surface.center.chatSessions.append(chat)
        return chat
    }

    func testSelectionCommentsAccumulateAndSubmitOnce() throws {
        let controller = try window()
        let surface = controller.surface
        let chat = side(surface)
        surface.switchTo(chat)
        surface.input = "一起核对"
        surface.replyQuotes.append(ReplyQuote(text: "原回答"))
        let reply = PageReply()
        let image = try directory().appendingPathComponent("选区.png")
        let cases: [(PageReply.Target, String, String)] = [
            (.text("正文"), "网页 A", "精简第一句"),
            (.range(label: "B2", text: "12"), "表格 B", "检查数值"),
            (.region(label: "框选区域", text: "", image: image), "文件 C", "调整对齐"),
            (.text("输出"), "终端 D", "")
        ]
        for (selection, source, note) in cases {
            reply.documentSelected(.init(target: selection, first: .zero, last: .zero))
            reply.open(target: chat, source: source)
            reply.draft = note
            reply.commit(.add, on: surface)
            reply.commit(.add, on: surface)
            XCTAssertNil(reply.anchor)
            XCTAssertFalse(reply.composing)
        }
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.isBusy)
        XCTAssertEqual(surface.replyQuotes.count, 5)
        XCTAssertEqual(surface.input, "一起核对")
        surface.removeQuote(id: surface.replyQuotes[0].id)
        surface.replyQuotes[1].note = "复算这格"
        surface.switchTo(surface.center.mainChat)
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        surface.switchTo(chat)
        XCTAssertEqual(surface.replyQuotes.count, 4)
        surface.submit()
        defer { surface.cancel() }
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        let messages = chat.messages.filter { $0.role == .user }
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertEqual(message.imagePaths, [image.path])
        XCTAssertFalse(message.text.contains("原回答"))
        var rest = message.text[...]
        for part in ["正文", "网页 A", "精简第一句", "表格 B B2", "复算这格", "附图 1", "文件 C", "调整对齐", "终端 D", "一起核对"] {
            rest = rest[try XCTUnwrap(rest.range(of: part), part).upperBound...]
        }
    }

    func testReturnAddsAtSelectionAndCommandReturnSendsTheBatch() async throws {
        let controller = try window()
        let surface = controller.surface
        let chat = side(surface)
        surface.switchTo(chat)
        defer { surface.cancel() }
        surface.input = "合并处理"
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                            styleMask: .borderless, backing: .buffered, defer: false)
        let transcript = TranscriptContainerNSView(frame: host.contentLayoutRect)
        host.contentView = transcript
        let text = SelectableMarkdownTextView()
        text.frame = NSRect(x: 24, y: 150, width: 300, height: 60)
        transcript.addSubview(text)
        text.quoteReplyTarget = surface
        text.string = "原文甲原文乙"

        func open(_ location: Int) async throws -> NSTextView {
            host.makeFirstResponder(text)
            text.setSelectedRange(NSRange(location: location, length: 3))
            SelectionReplyPopup.shared.reply(from: text)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(text.selectedRange(), NSRange(location: location, length: 3))
            let editor = try XCTUnwrap(host.firstResponder as? NSTextView)
            XCTAssertFalse(editor === text)
            return editor
        }

        func press(_ modifiers: NSEvent.ModifierFlags, code: UInt16 = 36) throws {
            let key = code == 53 ? "\u{1b}" : "\r"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: host.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }

        let editor = try await open(0)
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        editor.setMarkedText("zhu", selectedRange: NSRange(location: 3, length: 0),
                             replacementRange: editor.selectedRange())
        XCTAssertTrue(editor.hasMarkedText())
        try press([])
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        editor.unmarkText()
        editor.insertText("注释甲", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        XCTAssertEqual(text.selectedRange(), NSRange(location: 0, length: 3))
        try press(.shift)
        editor.insertText("下一行", replacementRange: editor.selectedRange())
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        try press([])
        XCTAssertEqual(surface.replyQuotes.map(\.text), ["原文甲"])
        XCTAssertEqual(surface.replyQuotes.map(\.note), ["注释甲\n下一行"])
        XCTAssertEqual(surface.input, "合并处理")
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.isBusy)

        XCTAssertEqual(text.selectedRange().length, 0)
        let cancelled = try await open(3)
        cancelled.insertText("撤销本条", replacementRange: cancelled.selectedRange())
        try press([], code: 53)
        XCTAssertFalse(transcript.isEditingSelection)
        XCTAssertEqual(text.selectedRange().length, 0)
        XCTAssertEqual(surface.replyQuotes.map(\.text), ["原文甲"])
        XCTAssertEqual(surface.input, "合并处理")
        XCTAssertTrue(chat.messages.isEmpty)

        let next = try await open(3)
        XCTAssertEqual(next.string, "")
        next.insertText("注释乙", replacementRange: next.selectedRange())
        try press([.command, .numericPad], code: 76)
        XCTAssertEqual(text.selectedRange().length, 0)
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        let messages = chat.messages.filter { $0.role == .user }
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertEqual(message.text, "引用 1\n> 原文甲\n\n注释甲\n下一行\n\n引用 2\n> 原文乙\n\n注释乙\n\n补充说明\n合并处理")
    }

    func testDirectSendOnlySubmitsTheSelectedDestinationOnce() throws {
        let controller = try window()
        let surface = controller.surface
        let author = side(surface)
        let destination = side(surface)
        surface.switchTo(author)
        surface.input = "留在原会话"
        let reply = PageReply()
        reply.documentSelected(.init(target: .range(label: "A1", text: "18"), first: .zero, last: .zero))
        reply.open(target: destination, source: "统计表")
        reply.draft = "核对"
        reply.commit(.send, on: surface)
        defer { surface.cancel() }
        surface.input = "新草稿"
        reply.commit(.send, on: surface)
        XCTAssertTrue(surface.selectedChat === destination)
        XCTAssertEqual(surface.input, "新草稿")
        XCTAssertEqual(author.draftInput, "留在原会话")
        XCTAssertTrue(author.messages.isEmpty)
        XCTAssertEqual(destination.messages.filter { $0.role == .user }.map(\.text), ["> 18\n> 统计表 A1\n\n核对"])
    }

    func testQuoteButtonsAddThenSendWithPointer() throws {
        let controller = try window()
        let surface = controller.surface
        let chat = side(surface)
        surface.switchTo(chat)
        defer { surface.cancel() }

        func click(_ title: String, width: CGFloat, selection: String) throws {
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 360),
                                styleMask: .borderless, backing: .buffered, defer: false)
            let reply = PageReply()
            let rect = NSRect(x: 30, y: 40, width: 90, height: 20)
            reply.documentSelected(.init(target: .text(selection), first: rect, last: rect))
            reply.open(target: chat, source: "网页")
            let overlay = PageReplyOverlayNSView(reply: reply, source: { "" }, surface: surface)
            host.contentView = overlay
            overlay.layoutSubtreeIfNeeded()
            let button = try XCTUnwrap(overlay.subviews.flatMap(\.subviews).first { $0.accessibilityLabel() == title })
            let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
            XCTAssertTrue(overlay.hitTest(button.convert(center, to: overlay.superview)) === button)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: button.convert(center, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: host.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 0))
            button.mouseUp(with: event)
            XCTAssertFalse(reply.composing)
        }

        try click("添加注释", width: 245, selection: "第一处")
        XCTAssertEqual(surface.replyQuotes.map(\.text), ["第一处"])
        XCTAssertTrue(chat.messages.isEmpty)
        try click("发送", width: 480, selection: "第二处")
        XCTAssertEqual(chat.messages.filter { $0.role == .user }.map(\.text), ["引用 1\n> 第一处\n> 网页\n\n引用 2\n> 第二处\n> 网页"])
    }

    func testUnavailableQuoteTargetCannotSendAnotherDraft() throws {
        let controller = try window()
        let surface = controller.surface
        let chat = side(surface)
        surface.switchTo(chat)
        surface.input = "保留的正文"
        let removed = ChatSession(agent: EchoAgentBridge(), permissionMode: .auto)
        let reply = PageReply()
        reply.documentSelected(.init(target: .text("段落"), first: .zero, last: .zero))
        reply.open(target: removed, source: "文件")
        reply.commit(.send, on: surface)
        XCTAssertTrue(reply.composing)
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        XCTAssertTrue(surface.selectedChat === chat)
        chat.isReconfiguring = true
        defer { chat.isReconfiguring = false }
        reply.draftTarget = chat
        reply.commit(.send, on: surface)
        XCTAssertEqual(surface.replyQuotes.map(\.text), ["段落"])
        XCTAssertEqual(surface.input, "保留的正文")
        XCTAssertTrue(chat.messages.isEmpty)
    }

    func testRegionAndFileBatchKeepDraftOwnership() throws {
        let controller = try window()
        let surface = controller.surface
        let author = surface.selectedChat
        let other = side(surface)
        let folder = try directory()
        let file = folder.appendingPathComponent("原件.txt")
        let shot = folder.appendingPathComponent("选区.png")
        try Data().write(to: file)
        try Data().write(to: shot)
        surface.input = "原来的文字"
        surface.replyQuotes.append(ReplyQuote(text: "原来的引用"))
        controller.stageFiles([file])
        surface.switchTo(other)
        surface.input = "另一份草稿"
        controller.stageRegion(shot, frontmostApp: "访达", target: author)
        XCTAssertTrue(surface.attachments.isEmpty)
        XCTAssertTrue(surface.selectedChat === other)
        surface.switchTo(author)
        XCTAssertEqual(surface.attachments.map(\.url), [file, shot])
        let batch = try XCTUnwrap(surface.attachments.last?.batch)
        let payload = surface.center.agentPayload(text: "", attached: surface.attachments)
        if case .text(let text) = payload.input.first { XCTAssertFalse(text.contains("访达")) }
        surface.moveAttachments(batch, to: other)
        XCTAssertTrue(surface.selectedChat === other)
        XCTAssertTrue(surface.replyQuotes.isEmpty)
        XCTAssertEqual(surface.input, "另一份草稿")
        XCTAssertEqual(surface.attachments.map(\.url), [shot])
        XCTAssertTrue(FileManager.default.fileExists(atPath: shot.path))
        surface.removeAttachment(try XCTUnwrap(surface.attachments.first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shot.path))
        surface.switchTo(author)
        XCTAssertEqual(surface.input, "原来的文字")
        XCTAssertEqual(surface.replyQuotes.first?.text, "原来的引用")
        XCTAssertEqual(surface.attachments.map(\.url), [file])
        surface.removeAttachment(try XCTUnwrap(surface.attachments.first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        surface.center.closeSession(other)
        try Data().write(to: shot)
        controller.stageRegion(shot, frontmostApp: nil, target: other)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shot.path))
    }

    func testQuoteEditorUpdatesOnlyItsOwnNoteAndCanOmitTheSource() throws {
        let controller = try window()
        let surface = controller.surface
        let reply = PageReply()
        surface.replyQuotes.append(ReplyQuote(text: "会话原文"))
        reply.documentSelected(.init(target: .range(label: "C8", text: "19"), first: .zero, last: .zero))
        reply.open(target: surface.selectedChat, source: "工作簿地址")
        reply.commit(.add, on: surface)
        surface.replyQuotes.append(ReplyQuote(text: "结论"))
        let list = ComposerQuotesView(frame: NSRect(x: 0, y: 0, width: 450, height: 104))
        list.surface = surface
        list.configure(surface.replyQuotes)
        list.layoutSubtreeIfNeeded()
        let rows = try XCTUnwrap(list.documentView?.subviews)
        XCTAssertEqual(rows.count, 3)
        XCTAssertGreaterThan(try XCTUnwrap(list.documentView?.frame.height), list.height)
        let field = try XCTUnwrap(rows[1].subviews.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        field.stringValue = "把这个改成 20"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        let source = try XCTUnwrap(rows[1].subviews.compactMap { $0 as? WaiIconButton }.first { $0.symbol == "link" })
        source.action?()
        XCTAssertEqual(surface.replyQuotes.map(\.note), ["", "把这个改成 20", ""])
        let result = ReplyQuote.compose(surface.replyQuotes, body: "")
        XCTAssertTrue(result.contains("C8"))
        XCTAssertFalse(result.contains("工作簿地址"))
        XCTAssertTrue(surface.hasMessage)
        XCTAssertTrue(surface.selectedChat.messages.isEmpty)
    }

    func testRegionQuoteKeepsItsImageUntilExplicitRemoval() throws {
        let controller = try window()
        let surface = controller.surface
        let file = try directory().appendingPathComponent("框选.png")
        let reply = PageReply()
        try Data().write(to: file)
        reply.documentSelected(.init(target: .region(label: "选区", text: "", image: file), first: .zero, last: .zero))
        reply.open(target: surface.selectedChat, source: "网页 A")
        reply.commit(.add, on: surface)
        reply.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        surface.removeQuote(id: try XCTUnwrap(surface.replyQuotes.first?.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(surface.hasMessage)
    }

    func testNewConversationPreservesQuotesAndCancellingLeavesDraftAlone() throws {
        let controller = try window()
        let surface = controller.surface
        let original = side(surface)
        surface.switchTo(original)
        surface.replyQuotes.append(ReplyQuote(text: "保留在原会话"))
        let reply = PageReply()
        let shot = try directory().appendingPathComponent("取消.png")
        try Data().write(to: shot)
        reply.documentSelected(.init(target: .region(label: "选区", text: "", image: shot), first: .zero, last: .zero))
        reply.open(target: original, source: "网页")
        reply.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: shot.path))
        surface.newConversation()
        XCTAssertFalse(surface.selectedChat === original)
        XCTAssertFalse(surface.hasMessage)
        surface.switchTo(original)
        XCTAssertEqual(surface.replyQuotes.map(\.text), ["保留在原会话"])
        XCTAssertTrue(original.messages.isEmpty)
    }

    func testServiceDeclarationMatchesReceiverAndDefaultShortcut() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("app-desktop/App/Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let services = try XCTUnwrap(info["NSServices"] as? [[String: Any]])
        let item = try XCTUnwrap(services.first { $0["NSMessage"] as? String == "sendFilesToWAI" })
        XCTAssertEqual(item["NSPortName"] as? String, info["CFBundleName"] as? String)
        XCTAssertEqual(item["NSSendTypes"] as? [String], [NSPasteboard.PasteboardType.fileURL.rawValue])
        XCTAssertEqual(KeyCombo.decode(KeyCombo.defaultCaptureRegion.encoded), KeyCombo.defaultCaptureRegion)
        XCTAssertNotEqual(KeyCombo.defaultCaptureRegion, KeyCombo.defaultSummon)
    }

    func testFinderServiceAndTreeShareTheComposer() throws {
        let controller = try window()
        let root = try directory()
        let folder = root.appendingPathComponent("图集.png", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("两 个字.txt")
        try Data().write(to: file)
        let panel = controller.navigation.rightPanel
        panel.open(.file(root))
        let session = panel.fileSession(for: try XCTUnwrap(panel.selectedTab))
        let surface = controller.surface
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var error: NSString?
        XCTAssertTrue(controller.responds(to: NSSelectorFromString("sendFilesToWAI:userData:error:")))
        board.setString(file.path, forType: .string)
        controller.sendFilesToWAI(board, userData: nil, error: &error)
        XCTAssertNotNil(error)
        XCTAssertTrue(surface.attachments.isEmpty)
        error = nil
        board.clearContents()
        XCTAssertTrue(board.writeObjects([folder as NSURL, file as NSURL]))
        controller.navigation.page = .home
        panel.isMaximized = true
        controller.sendFilesToWAI(board, userData: nil, error: &error)
        XCTAssertNil(error)
        XCTAssertEqual(controller.navigation.page, .session)
        XCTAssertFalse(panel.isMaximized)
        XCTAssertEqual(surface.attachments.map(\.url.path), [folder.path, file.path])
        XCTAssertEqual(surface.attachments.first?.batch, surface.attachments.last?.batch)
        XCTAssertEqual(surface.center.agentPayload(text: "", attached: surface.attachments).filePaths, [folder.path, file.path])
        surface.attachments = []
        for entries in [FileListMenu.folder(folder, session: session), FileListMenu.file(file, session: session)] {
            let item = try XCTUnwrap(entries.first { $0.title == "发送给 WAI" })
            item.action()
            item.action()
        }
        XCTAssertEqual(surface.attachments.map(\.url.path), [folder.path, file.path])
        XCTAssertTrue(surface.selectedChat.messages.isEmpty)
        XCTAssertFalse(surface.selectedChat.isBusy)
    }

    func testOnlyArrowTogglesRootAndNestedFolders() async throws {
        let root = try directory()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("父/子"), withIntermediateDirectories: true)
        guard case .loaded(let parents) = FolderListing.read(root), let parent = parents.first?.url,
              case .loaded(let children) = FolderListing.read(parent), let child = children.first?.url else {
            return XCTFail("未读到嵌套文件夹")
        }
        let session = FileTabSession(url: root)
        let list = FileListNSView(session: session)
        let window = FileTreeTestWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = list
        let table = try XCTUnwrap(list.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first)
        func click(_ row: Int, x: CGFloat, count: Int = 1) async throws {
            for _ in 0..<100 where table.numberOfRows <= row {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            list.layoutSubtreeIfNeeded()
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            let point = cell.convert(NSPoint(x: x, y: cell.bounds.midY), to: nil)
            window.pointer = point
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
            table.mouseDown(with: event)
        }
        try await click(0, x: 17)
        for _ in 0..<100 where table.numberOfRows < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        list.layoutSubtreeIfNeeded()
        let folder = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertEqual(folder.subviews.first?.layer?.backgroundColor, RightPanelNSInk.hoverFill.cgColor)
        try await click(0, x: 17, count: 2)
        XCTAssertTrue(session.expanded.isEmpty)
        try await click(0, x: 17, count: 3)
        XCTAssertEqual(session.expanded, [parent])
        try await click(0, x: 17, count: 4)
        XCTAssertTrue(session.expanded.isEmpty)
        try await click(0, x: 65)
        XCTAssertTrue(session.expanded.isEmpty)
        try await click(0, x: 17)
        XCTAssertTrue(session.expanded.contains(parent))
        try await click(1, x: 31)
        XCTAssertTrue(session.expanded.contains(child))
        try await click(1, x: 47)
        try await click(0, x: 65)
        XCTAssertEqual(session.expanded.count, 2)
        try await click(1, x: 31)
        XCTAssertEqual(session.expanded, [parent])
        try await click(0, x: 17, count: 2)
        XCTAssertEqual(session.folder, root)
        XCTAssertTrue(session.expanded.isEmpty)
        try await click(0, x: 65, count: 2)
        XCTAssertEqual(session.folder, parent)
    }
}
