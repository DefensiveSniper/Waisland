import XCTest
@testable import Waisland

@MainActor
final class PanelObjectChecksTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let previous = KeychainStore.bypass
        KeychainStore.bypass = true
        addTeardownBlock { KeychainStore.bypass = previous }
    }

    private func chat() -> ChatSession {
        ChatSession(role: .side, agent: EchoAgentBridge(), permissionMode: .auto)
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.resolvingSymlinksInPath()
    }

    func testMovedDirectoryFollowsOnlyTheKnownFileAndRejectsReusedName() throws {
        let panel = RightPanelModel(), owner = chat(), other = chat()
        panel.syncScope(for: owner)
        let root = try folder(), old = root.appendingPathComponent("a", isDirectory: true)
        let new = root.appendingPathComponent("new b", isDirectory: true)
        let file = old.appendingPathComponent("notes.txt"), moved = new.appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: file)
        panel.roll.received([.file(file)], by: owner)
        panel.open(.file(file))
        let tab = try XCTUnwrap(panel.selectedTab)
        defer { panel.close(tab.id) }
        let editor = panel.fileSession(for: tab)
        try FileManager.default.moveItem(at: old, to: new)
        editor.onItemMoved?(old, new)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: file)
        let status = try XCTUnwrap(panel.context(for: owner, target: file.path))
        XCTAssertTrue(status.untrusted.contains(moved.path))
        XCTAssertFalse(panel.roll.checks.checkFiles([file.path], for: owner, panel: panel).ok)
        XCTAssertTrue(panel.roll.checks.checkFiles([moved.path], for: owner, panel: panel).ok)
        XCTAssertNotNil(panel.context(for: owner, target: moved.path))
        XCTAssertNil(panel.context(for: other, target: moved.path))
        XCTAssertNil(panel.context(for: owner, target: new.appendingPathComponent("sibling").path))
        panel.roll.forget(owner.id)
        XCTAssertNil(panel.context(for: owner, target: moved.path))
    }

    func testPrivateMoveInvalidatesOtherChatsWithoutSharingTheNewName() throws {
        let root = try folder(), old = root.appendingPathComponent("item")
        let new = root.appendingPathComponent("private")
        let center = SessionCenter(botCluster: BotCluster(directory: try folder()))
        let panel = RightPanelModel(), owner = chat(), viewer = chat()
        center.chatSessions += [owner, viewer]
        panel.roll.center = center
        viewer.memoryEnabled = false
        panel.syncScope(for: viewer)
        try Data("draft".utf8).write(to: old)
        panel.roll.received([.file(old)], by: owner)
        try FileManager.default.moveItem(at: old, to: new)
        panel.roll.moved(old, to: new, tab: UUID(), scope: .shared)
        let info = try XCTUnwrap(panel.context(for: owner, target: old.path))
        XCTAssertFalse(info.untrusted.contains(new.path))
        XCTAssertNil(panel.context(for: owner, target: new.path))
        XCTAssertFalse(panel.roll.checks.checkFiles([old.path], for: owner, panel: panel).ok)
    }

    func testBridgeRequiresBoundSessionAndStopsOnChangeInBypass() async throws {
        let panel = RightPanelModel(), previous = BrowserTools.panel
        BrowserTools.panel = panel
        defer { BrowserTools.panel = previous }
        let center = SessionCenter(botCluster: BotCluster(directory: try folder()))
        let island = IslandViewModel(center: center)
        let dispatcher = DesktopToolDispatcher()
        dispatcher.island = island
        let chat = island.activeChat, file = try folder().appendingPathComponent("draft")
        try Data("a".utf8).write(to: file)
        panel.roll.received([.file(file)], by: chat)
        let data = try JSONSerialization.data(withJSONObject: [
            "tool": "internal_file_check", "callId": "check", "arguments": ["paths": [file.path]]
        ])
        let params = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let request = try XCTUnwrap(IslandInvocation(params))
        func check(_ key: UUID, role: SessionRole?) async -> EventKitService.Outcome {
            await dispatcher.callTool(request.tool, request.arguments, callerKey: key.uuidString,
                                      expectedRole: role, permission: .bypass)
        }
        let http = await check(chat.id, role: nil)
        let wrong = await check(UUID(), role: chat.role)
        let allowed = await check(chat.id, role: chat.role)
        XCTAssertFalse(http.ok)
        XCTAssertFalse(wrong.ok)
        XCTAssertTrue(allowed.ok, allowed.message)
        try Data("b".utf8).write(to: file, options: .atomic)
        let stopped = await check(chat.id, role: chat.role)
        XCTAssertFalse(stopped.ok)
        XCTAssertTrue(stopped.message.contains("internal_context"))
    }

    func testReplacementRequiresFreshObjectAndAnEditRequiresFreshVersion() throws {
        let panel = RightPanelModel(), owner = chat(), other = chat()
        panel.syncScope(for: owner)
        let root = try folder(), file = root.appendingPathComponent("same.txt")
        try Data("abc".utf8).write(to: file)
        panel.open(.file(file))
        let tab = try XCTUnwrap(panel.selectedTab)
        defer { panel.close(tab.id) }
        let checks = panel.roll.checks
        panel.roll.received([.file(file)], by: owner)
        try Data("changed".utf8).write(to: file)
        XCTAssertNotNil(panel.context(for: owner))
        XCTAssertFalse(checks.checkFiles([file.path], for: owner, panel: panel).ok)
        XCTAssertNotNil(panel.context(for: owner, target: file.path))
        XCTAssertTrue(checks.checkFiles([file.path], for: owner, panel: panel).ok)
        let before = try XCTUnwrap(FileStamp.read(file)?.modified)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("original"))
        try Data("changed".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: file.path)
        XCTAssertTrue(checks.checkFiles([file.path], for: other, panel: panel).ok)
        XCTAssertNotNil(panel.context(for: owner, target: file.path))
        XCTAssertFalse(checks.checkFiles([file.path], for: owner, panel: panel).ok)
        XCTAssertNotNil(panel.context(for: owner, target: panel.objectName(tab)))
        XCTAssertTrue(checks.checkFiles([file.path], for: owner, panel: panel).ok)
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(checks.checkFiles([file.path], for: owner, panel: panel).ok)
    }

    func testUnsavedAliasProtectsWholePatchAndKeepsEditorConflict() async throws {
        let panel = RightPanelModel(), owner = chat()
        let root = try folder(), file = root.appendingPathComponent("local.txt")
        let alias = root.appendingPathComponent("other.txt")
        try Data("original".utf8).write(to: file)
        try FileManager.default.linkItem(at: file, to: alias)
        panel.open(.file(file))
        let tab = try XCTUnwrap(panel.selectedTab)
        let editor = panel.fileSession(for: tab)
        defer { editor.tearDown() }
        for _ in 0..<100 where editor.document == nil { try await Task.sleep(for: .milliseconds(10)) }
        editor.editorDidChange("unsaved")
        XCTAssertTrue(editor.isDirty)
        panel.switchScope(to: .research("other"))
        let paths = [root.appendingPathComponent("first.txt").path, alias.path]
        let result = panel.roll.checks.checkFiles(paths, for: owner, panel: panel)
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.message.contains("未保存"))
        XCTAssertFalse(result.message.contains(file.path))
        try Data("external".utf8).write(to: file, options: .atomic)
        XCTAssertFalse(panel.roll.checks.checkFiles([file.path], for: owner, panel: panel).ok)
        XCTAssertFalse(editor.save())
        XCTAssertEqual(editor.text, "unsaved")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external")
    }

    func testNewTargetBindsToExistingAncestorAndLinkDestination() throws {
        let panel = RightPanelModel(), owner = chat()
        let a = try folder(), b = try folder(), root = try folder()
        let link = root.appendingPathComponent("link")
        let target = link.appendingPathComponent("nested/new.txt")
        func check() -> EventKitService.Outcome {
            panel.roll.checks.checkFiles([target.path], for: owner, panel: panel)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let before = check()
        XCTAssertTrue(before.ok)
        XCTAssertEqual(check().message, before.message)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
        XCTAssertTrue(check().ok)
        XCTAssertNotEqual(check().message, before.message)
        try FileManager.default.removeItem(at: b)
        XCTAssertFalse(check().ok)
        for paths in [[], ["relative"], ["/bad\u{0}name"]] {
            XCTAssertFalse(panel.roll.checks.checkFiles(paths, for: owner, panel: panel).ok)
        }
    }

    func testLiveShellChangesAreCheckedImmediatelyBeforeInputForEachChat() async throws {
        let root = try folder(), next = root.appendingPathComponent("sub dir", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let panel = RightPanelModel(), owner = chat(), other = chat()
        let previous = TerminalTools.panel
        TerminalTools.panel = panel
        defer { TerminalTools.panel = previous }
        let id = panel.openTerminal(cwd: root, openedByWAI: true)
        let tab = try XCTUnwrap(panel.selectedTab)
        let label = TerminalTools.label(for: id)
        let env = ProcessInfo.processInfo.environment
        func withLocalShell<T>(_ body: () -> T) -> T {
            setenv("HOME", root.path, 1)
            setenv("SHELL", "/bin/sh", 1)
            setenv("WAI_TERMINAL_ROOT", root.path, 1)
            defer {
                for key in ["HOME", "SHELL", "WAI_TERMINAL_ROOT"] {
                    if let old = env[key] { setenv(key, old, 1) } else { unsetenv(key) }
                }
            }
            return body()
        }
        let session = withLocalShell { panel.terminalSession(for: tab) }
        defer { session.tearDown(synchronous: true) }
        func call(_ tool: String, _ caller: ChatSession) async throws -> EventKitService.Outcome {
            let args: [String: Any] = ["session": label, "text": "touch marker", "wait_ms": 250, "key": "enter"]
            let result = await TerminalTools.call(tool, args, island: nil, caller: caller)
            return try XCTUnwrap(result)
        }
        for _ in 0..<100 where session.localShellDirectory?.path != root.path {
            try await Task.sleep(for: .milliseconds(15))
        }
        let unobserved = try await call("terminal_run", owner)
        XCTAssertFalse(unobserved.ok)
        let initial = try await call("terminal_read", owner)
        XCTAssertTrue(initial.message.hasPrefix("cwd: " + root.path), initial.message)
        withLocalShell { session.restart() }
        for _ in 0..<100 where session.localShellDirectory?.path != root.path {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.localShellDirectory?.path, root.path)
        let restarted = try await call("terminal_run", owner)
        XCTAssertFalse(restarted.ok)
        XCTAssertTrue(restarted.message.contains("terminal_read"), restarted.message)
        _ = try await call("terminal_read", owner)
        session.process?.send(data: Array("cd 'sub dir'\r".utf8)[...])
        for _ in 0..<100 where session.localShellDirectory?.path != next.path {
            try await Task.sleep(for: .milliseconds(15))
        }
        let second = try await call("terminal_tabs", other)
        XCTAssertTrue(second.message.contains(next.path), second.message)
        let meta: [String: Any] = ["tool_name": "terminal_run", "tool_params": ["session": label, "text": "pwd"]]
        let firstApproval = try XCTUnwrap(AppServerBridge.terminalApprovalBody(meta: meta, caller: owner.id))
        let secondApproval = try XCTUnwrap(AppServerBridge.terminalApprovalBody(meta: meta, caller: other.id))
        XCTAssertTrue(firstApproval.contains("（" + root.path + "）"))
        XCTAssertTrue(secondApproval.contains("（" + next.path + "）"))
        for tool in ["terminal_run", "terminal_send_key", "terminal_close"] {
            let stopped = try await call(tool, owner)
            XCTAssertFalse(stopped.ok)
            XCTAssertTrue(stopped.message.contains("terminal_read"), stopped.message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.appendingPathComponent("marker").path))
        let updated = try await call("terminal_read", owner)
        XCTAssertTrue(updated.message.hasPrefix("cwd: " + next.path))
        let sent = try await call("terminal_run", owner)
        XCTAssertTrue(sent.ok, sent.message)
        XCTAssertTrue(FileManager.default.fileExists(atPath: next.appendingPathComponent("marker").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("marker").path))
        panel.close(id)
        XCTAssertNil(TerminalTools.location(of: label, for: owner.id))
        XCTAssertNil(TerminalTools.location(of: label, for: other.id))
    }
}
