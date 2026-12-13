import XCTest
import SQLite3
@testable import Waisland

final class SlashCommandTests: XCTestCase {
    /// 构造 Slash 分类测试使用的 skill。origin 决定它落进「技能」还是「Playbook」分组。
    private func artifact(slug: String, origin: SkillOrigin) -> LearnedSkill {
        LearnedSkill(
            slug: slug,
            title: slug,
            subtitle: "测试资产",
            sourceGoal: "",
            source: origin == .playbook ? "rec-test" : "",
            ts: "2026-07-12T00:00:00Z",
            path: "/tmp/\(slug)/SKILL.md",
            status: "adopted",
            confidence: "medium",
            version: 1,
            execRate: nil,
            needsRefine: false,
            thumbsUp: 0,
            thumbsDown: 0,
            origin: origin,
            body: "测试正文",
            active: true
        )
    }

    /// 验证补全原生命令只更新草稿，不会提前打开命令对应的界面。
    @MainActor
    func testSlashCompletionDoesNotExecuteNativeCommand() throws {
        let resume = try XCTUnwrap(SlashCommandSpec.all.first(where: { $0.name == "resume" }))
        let viewModel = IslandViewModel()
        viewModel.mode = .expanded
        viewModel.input = "/res"
        viewModel.slashUpdate(for: viewModel.input)
        viewModel.slashSelection = try XCTUnwrap(
            viewModel.slashItems.firstIndex(of: .command(resume))
        )

        XCTAssertTrue(viewModel.slashComplete())
        XCTAssertEqual(viewModel.input, "/resume")
        XCTAssertFalse(viewModel.slashOpen)
        XCTAssertFalse(viewModel.sessionPickerOpen)
    }

    /// 验证完整 `/resume` 回车会把 Slash 原子替换为会话选择器，不发布无覆盖层中间态。
    @MainActor
    func testResumeAcceptAtomicallyReplacesSlashOverlay() throws {
        let resume = try XCTUnwrap(SlashCommandSpec.all.first(where: { $0.name == "resume" }))
        let viewModel = IslandViewModel()
        viewModel.mode = .expanded
        viewModel.input = "/resume"
        viewModel.slashUpdate(for: viewModel.input)
        viewModel.slashSelection = try XCTUnwrap(
            viewModel.slashItems.firstIndex(of: .command(resume))
        )
        var transitions: [ComposerOverlay] = []
        let observation = viewModel.$composerOverlay.dropFirst().sink { transitions.append($0) }

        XCTAssertTrue(viewModel.slashAccept())

        XCTAssertEqual(transitions, [.sessionPicker])
        XCTAssertFalse(viewModel.slashOpen)
        XCTAssertTrue(viewModel.sessionPickerOpen)
        withExtendedLifetime(observation) {}
    }

    /// 验证直接提交、`/res` 选候选后提交、完整命令回车三条入口进入相同覆盖层状态。
    @MainActor
    func testAllResumeEntryPathsReachSameOverlayState() throws {
        let resume = try XCTUnwrap(SlashCommandSpec.all.first(where: { $0.name == "resume" }))
        let exact = IslandViewModel()
        exact.mode = .expanded
        exact.input = "/resume"
        exact.submit()

        let completed = IslandViewModel()
        completed.mode = .expanded
        completed.input = "/res"
        completed.slashUpdate(for: completed.input)
        completed.slashSelection = try XCTUnwrap(
            completed.slashItems.firstIndex(of: .command(resume))
        )
        XCTAssertTrue(completed.slashComplete())
        completed.submit()

        let accepted = IslandViewModel()
        accepted.mode = .expanded
        accepted.input = "/resume"
        accepted.slashUpdate(for: accepted.input)
        accepted.slashSelection = try XCTUnwrap(
            accepted.slashItems.firstIndex(of: .command(resume))
        )
        XCTAssertTrue(accepted.slashAccept())

        XCTAssertEqual(exact.composerOverlay, .sessionPicker)
        XCTAssertEqual(completed.composerOverlay, exact.composerOverlay)
        XCTAssertEqual(accepted.composerOverlay, exact.composerOverlay)
    }

    /// 验证命令候选只替换当前 slash token，不改变此前已经输入的内容。
    func testCommandCompletionOnlyRewritesActiveToken() throws {
        let resume = try XCTUnwrap(SlashCommandSpec.all.first(where: { $0.name == "resume" }))

        XCTAssertEqual(
            SlashMenu.completedText(for: .command(resume), in: "继续 /res"),
            "继续 /resume"
        )
    }

    /// 验证只有独立、完整提交的内置命令才会进入执行解析。
    func testExactCommandRejectsPartialInlineAndParameterizedText() {
        XCTAssertEqual(SlashMenu.exactCommand(in: "/resume")?.name, "resume")
        XCTAssertEqual(SlashMenu.exactCommand(in: "  /resume\n")?.name, "resume")
        XCTAssertNil(SlashMenu.exactCommand(in: "/res"))
        XCTAssertNil(SlashMenu.exactCommand(in: "继续 /resume"))
        XCTAssertNil(SlashMenu.exactCommand(in: "/resume later"))
    }

    /// 验证 Slash 空查询按“指令 → 技能 → Playbook”排序并保留独立分组。
    func testSlashItemsSeparateTraditionalSkillsAndComputerPlaybooks() {
        let skill = artifact(slug: "traditional-skill", origin: .installed)
        let playbook = artifact(slug: "computer-playbook", origin: .playbook)
        let items = SlashMenu.items(query: "", skills: [playbook, skill])
        let tail = Array(items.suffix(2))

        XCTAssertEqual(tail.map(\.section), [.skill, .computerPlaybook])
        guard case .skill(let listedSkill) = tail[0],
              case .computerPlaybook(let listedPlaybook) = tail[1] else {
            return XCTFail("Slash 资产没有按技能与 Playbook 分类")
        }
        XCTAssertEqual(listedSkill.slug, skill.slug)
        XCTAssertEqual(listedPlaybook.slug, playbook.slug)
    }

    /// 验证 Computer Playbook 仍沿用标准 Skill slug 补全，不改变执行协议。
    func testComputerPlaybookCompletionUsesSkillSlug() {
        let playbook = artifact(slug: "computer-playbook", origin: .playbook)

        XCTAssertEqual(
            SlashMenu.completedText(for: .computerPlaybook(playbook), in: "请执行 /comp"),
            "请执行 computer-playbook "
        )
    }

    /// 验证双端移除指令与仅岛侧指令的可见边界。
    @MainActor
    func testSlashDroplistVisibilityBySurface() {
        let islandNames = SlashMenu.items(query: "", skills: [], includeIslandOnly: true).compactMap {
            if case .command(let spec) = $0 { return spec.name } else { return nil }
        }
        let desktopNames = SlashMenu.items(query: "", skills: [], includeIslandOnly: false).compactMap {
            if case .command(let spec) = $0 { return spec.name } else { return nil }
        }
        XCTAssertEqual(islandNames, [
            "side", "new", "resume", "fork", "rename", "compact",
            "skills", "memories", "goal", "plan", "teach", "research",
        ])
        XCTAssertEqual(desktopNames, [
            "side", "fork", "compact", "skills", "memories", "goal", "plan", "teach", "research",
        ])

        for removed in ["/stop", "/model", "/mcp", "/settings", "/window"] {
            XCTAssertNil(SlashMenu.exactCommand(in: removed))
            XCTAssertNil(SlashMenu.controlInvocation(in: removed))
        }

        let center = SessionCenter()
        let desktop = SurfaceState(center: center)
        desktop.slashUpdate(for: "/memories")
        XCTAssertTrue(desktop.slashOpen)
        XCTAssertEqual(desktop.slashItems.map(\.id), ["cmd:memories"])

        desktop.slashUpdate(for: "/new")
        XCTAssertFalse(desktop.slashOpen)

        let island = IslandViewModel(center: center)
        island.slashUpdate(for: "/memories")
        XCTAssertTrue(island.slashOpen)
        XCTAssertEqual(island.slashItems.map(\.id), ["cmd:memories"])
    }

    /// 验证关闭记忆的线程能从 state_5.sqlite 正确读回、侧聊不再触发后台收尾整理，且首轮前切换 `/memories` 不报错。
    @MainActor
    func testMemoryModeReadbackPreFirstTurnToggleAndWrapupGate() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-memory-mode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let sql = """
            CREATE TABLE threads (id TEXT PRIMARY KEY, memory_mode TEXT NOT NULL DEFAULT 'enabled');
            INSERT INTO threads (id, memory_mode) VALUES ('th-private', 'disabled');
            INSERT INTO threads (id, memory_mode) VALUES ('th-normal', 'enabled');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        XCTAssertFalse(ThreadTitleStore.memoryEnabled(of: "th-private", from: dbURL))
        XCTAssertTrue(ThreadTitleStore.memoryEnabled(of: "th-normal", from: dbURL))
        XCTAssertTrue(ThreadTitleStore.memoryEnabled(of: "th-missing", from: dbURL))
        XCTAssertEqual(ThreadTitleStore.disabledMemoryThreadIDs(from: dbURL), ["th-private"])

        // 首轮尚未建线程前关闭记忆应直接生效，不因缺线程抛错
        let bridge = AppServerBridge(config: .devDefault())
        try await bridge.setMemoryMode(enabled: false)

        let center = SessionCenter(botCluster: BotCluster(directory: dir.appendingPathComponent("tickets")))
        let chat = ChatSession(role: .side, agent: bridge, permissionMode: .auto)
        chat.dormantThreadID = "th-private"
        chat.messages = [ChatMessage(role: .user, text: "隐私内容")]
        XCTAssertTrue(center.needsSidechatWrapup(chat))

        chat.memoryEnabled = false
        XCTAssertFalse(center.needsSidechatWrapup(chat))
    }

    /// 验证 rollout 回放能还原中途切换 `/memories` 的分界线与无痕用户消息标记，且全程无痕首条前不插多余分界。
    func testRolloutTranscriptReconstructsMemoryBoundaryAndPrivateMessages() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-rollout-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let midFile = dir.appendingPathComponent("mid.jsonl")
        let midLines = [
            #"{"timestamp":"2026-12-09T05:00:00Z","type":"session_meta","payload":{"id":"t-mid","memory_mode":"enabled"}}"#,
            #"{"timestamp":"2026-12-09T05:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"公开问题"}}"#,
            #"{"timestamp":"2026-12-09T05:00:05Z","type":"event_msg","payload":{"type":"agent_message","message":"公开回答"}}"#,
            #"{"timestamp":"2026-12-09T05:01:00Z","type":"session_meta","payload":{"id":"t-mid","memory_mode":"disabled"}}"#,
            #"{"timestamp":"2026-12-09T05:01:05Z","type":"event_msg","payload":{"type":"user_message","message":"无痕问题"}}"#,
            #"{"timestamp":"2026-12-09T05:01:10Z","type":"event_msg","payload":{"type":"agent_message","message":"无痕回答"}}"#,
            #"{"timestamp":"2026-12-09T05:02:00Z","type":"session_meta","payload":{"id":"t-mid","memory_mode":"enabled"}}"#,
            #"{"timestamp":"2026-12-09T05:02:05Z","type":"event_msg","payload":{"type":"user_message","message":"恢复后问题"}}"#,
        ].joined(separator: "\n") + "\n"
        try midLines.write(to: midFile, atomically: true, encoding: .utf8)

        let midMessages = SessionStore.transcript(of: midFile)
        XCTAssertEqual(midMessages.count, 7)
        XCTAssertEqual(midMessages[0].text, "公开问题")
        XCTAssertFalse(midMessages[0].isPrivateMessage)
        XCTAssertEqual(midMessages[2].memoryBoundary, .disabled)
        XCTAssertEqual(midMessages[3].text, "无痕问题")
        XCTAssertTrue(midMessages[3].isPrivateMessage)
        XCTAssertEqual(midMessages[5].memoryBoundary, .enabled)
        XCTAssertEqual(midMessages[6].text, "恢复后问题")
        XCTAssertFalse(midMessages[6].isPrivateMessage)

        // 全程无痕会话（开头即为 disabled）不插首条分界线，但首条用户消息带 isPrivateMessage
        let fullFile = dir.appendingPathComponent("full.jsonl")
        let fullLines = [
            #"{"timestamp":"2026-12-09T05:00:00Z","type":"session_meta","payload":{"id":"t-full","memory_mode":"disabled"}}"#,
            #"{"timestamp":"2026-12-09T05:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"开局无痕"}}"#,
            #"{"timestamp":"2026-12-09T05:00:05Z","type":"event_msg","payload":{"type":"agent_message","message":"收到"}}"#,
        ].joined(separator: "\n") + "\n"
        try fullLines.write(to: fullFile, atomically: true, encoding: .utf8)

        let fullMessages = SessionStore.transcript(of: fullFile)
        XCTAssertEqual(fullMessages.count, 2)
        XCTAssertNil(fullMessages[0].memoryBoundary)
        XCTAssertTrue(fullMessages[0].isPrivateMessage)
        XCTAssertFalse(fullMessages[1].isPrivateMessage)
    }

    /// 验证中途执行 `/memories` 追加记忆分界线、不回退历史消息，且分界线不污染时间分隔与定位栅栏。
    @MainActor
    func testMidSessionMemoriesToggleDividerAndFenceIsolation() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-mid-memories-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let center = SessionCenter(botCluster: BotCluster(directory: dir))
        let surface = SurfaceState(center: center)
        let chat = ChatSession(role: .side, agent: EchoAgentBridge(), permissionMode: .auto)
        center.chatSessions.append(chat)
        surface.switchTo(chat)

        let now = Date()
        chat.messages = [
            ChatMessage(role: .user, text: "先聊点公开内容", createdAt: now.addingTimeInterval(-120)),
            ChatMessage(role: .assistant, text: "好的", createdAt: now.addingTimeInterval(-115),
                        finishedAt: now.addingTimeInterval(-110)),
        ]
        // 已有消息后，Hero 切换方法不应再改写 memoryEnabled
        surface.toggleNewSideChatPrivacy(on: chat)
        XCTAssertTrue(chat.memoryEnabled)

        surface.input = "/memories"
        surface.submit()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(chat.memoryEnabled)
        XCTAssertEqual(chat.messages.count, 3)
        XCTAssertEqual(chat.messages[0].text, "先聊点公开内容")
        XCTAssertEqual(chat.messages[2].memoryBoundary, .disabled)

        let divider = chat.messages[2]
        let timeDividers = TranscriptTime.dividers(in: chat.messages, window: 0..<chat.messages.count)
        XCTAssertNil(timeDividers[divider.id])

        chat.messages.append(ChatMessage(role: .user, text: "隐私问题", isPrivateMessage: true, createdAt: now))
        let fenceItems = UserFenceRail.items(from: chat.messages)
        XCTAssertEqual(fenceItems.count, 2)
        XCTAssertEqual(fenceItems.map(\.preview), ["先聊点公开内容", "隐私问题"])
    }
}
