import Combine
import XCTest
@testable import Waisland

@MainActor
final class ResearchWorkflowTests: XCTestCase {
    private var tempRoot: URL!

    private final class CapturingBridge: AgentBridge, @unchecked Sendable {
        var sentInputs: [[AgentInputItem]] = []
        var resumedThreadIDs: [String] = []
        var replyText = "ok"
        var errorMessage: String?
        var emittedThreadID: String?

        func beginResume(id: String) {
            resumedThreadIDs.append(id)
        }

        func reply(to message: String) -> AsyncStream<AgentEvent> {
            reply(inputItems: [.text(message)])
        }
        func reply(inputItems: [AgentInputItem]) -> AsyncStream<AgentEvent> {
            sentInputs.append(inputItems)
            let text = replyText
            let err = errorMessage
            let tid = emittedThreadID
            return AsyncStream { continuation in
                if let tid { continuation.yield(.turnStarted(threadID: tid, turnID: "turn-1")) }
                if !text.isEmpty { continuation.yield(.token(text)) }
                if let err { continuation.yield(.error(err)) }
                continuation.yield(.done)
                continuation.finish()
            }
        }
    }

    override func setUp() {
        super.setUp()
        KeychainStore.bypass = true
        UserDefaults.standard.set(false, forKey: SettingsKeys.soundEnabled)
        UserDefaults.standard.set(false, forKey: SettingsKeys.notifEnabled)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-research-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        KeychainStore.bypass = false
        super.tearDown()
    }

    // MARK: - /research Slash 解析与路由

    func testResearchSlashSpecAndParsing() throws {
        let spec = try XCTUnwrap(SlashCommandSpec.all.first { $0.name == "research" })
        XCTAssertEqual(spec.title, "自主科研")
        XCTAssertEqual(spec.icon, "flask")
        XCTAssertFalse(spec.islandOnly)
        guard case .control(let action) = spec.kind else {
            return XCTFail("research 指令应为 control 类型")
        }
        XCTAssertEqual(action, .research)
        XCTAssertTrue(action.takesArgument)

        XCTAssertEqual(SlashMenu.completedText(for: .command(spec), in: "/res"), "/research ")
        XCTAssertEqual(SlashMenu.researchInvocation(in: "/research Zero-shot Time Series"), "Zero-shot Time Series")
        XCTAssertEqual(SlashMenu.researchInvocation(in: "  /research  \n"), "")
        XCTAssertNil(SlashMenu.researchInvocation(in: "帮我 /research x"))
        XCTAssertNil(SlashMenu.researchInvocation(in: "/researcher x"))

        let ctrl = SlashMenu.controlInvocation(in: "/research OOD Detection")
        XCTAssertEqual(ctrl?.0, .research)
        XCTAssertEqual(ctrl?.1, "OOD Detection")
    }

    func testSubmitResearchCreatesIsolatedSessionAndDispatchesOpeningPrompt() async throws {
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        center.researchRootOverride = tempRoot.appendingPathComponent("runs", isDirectory: true)
        var capturedBridges: [CapturingBridge] = []
        center.researchAgentFactory = { _ in
            let b = CapturingBridge()
            capturedBridges.append(b)
            return b
        }
        let surface = SurfaceState(center: center)
        let main = center.mainChat

        // 裸 /research 提交：直接创建并切入独立科研工作区，不弹用法警告、不自动派发空方向回合
        surface.input = "/research"
        surface.submit()
        XCTAssertEqual(center.researchSessions.count, 1)
        let bare = try XCTUnwrap(center.researchSessions.first)
        XCTAssertTrue(surface.selectedChat === bare)
        XCTAssertTrue(main.messages.isEmpty, "裸 /research 不应在主会话落警告")
        XCTAssertEqual(bare.displayTitle, "新科研会话")
        let bareStore = try XCTUnwrap(bare.researchStore)
        XCTAssertEqual(bareStore.board.direction, "")
        XCTAssertEqual(bareStore.board.status, .paused)
        XCTAssertEqual(bareStore.board.stageSummary(.stage0).state, .pending)
        XCTAssertTrue(try XCTUnwrap(capturedBridges.first).sentInputs.isEmpty, "空方向进入时不自动派发回合")

        // 空方向科研会话内发首条讨论消息：补填方向、切运行态并注入讨论上下文
        surface.submitResearchMessage("想研究时序零样本检索增强，先聊聊切入点", on: bare)
        let bareBridge = try XCTUnwrap(capturedBridges.first)
        for _ in 0..<50 where bareBridge.sentInputs.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(bareBridge.sentInputs.count, 1)
        XCTAssertEqual(bareStore.board.direction, "想研究时序零样本检索增强，先聊聊切入点")
        XCTAssertEqual(bareStore.board.status, .running)
        XCTAssertEqual(bareStore.board.stageSummary(.stage0).state, .running)
        guard case .text(let discussionPrompt) = bareBridge.sentInputs[0].first else {
            return XCTFail("首条讨论消息应派发文本提示词")
        }
        XCTAssertTrue(discussionPrompt.contains("coordinator.md"))
        XCTAssertTrue(discussionPrompt.contains(bareStore.paths.runDirectory.path))
        XCTAssertTrue(discussionPrompt.contains("想研究时序零样本检索增强，先聊聊切入点"))
        XCTAssertTrue(discussionPrompt.contains("research_ablesci_watch.py"))
        for _ in 0..<50 where bare.isBusy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let mirroredReply = try XCTUnwrap(bareStore.events.last { $0.kind == "coordinator_reply" })
        XCTAssertEqual(mirroredReply.actor, ResearchMemberDetail.coordinatorID)
        XCTAssertEqual(mirroredReply.title, "主控回复")
        XCTAssertEqual(mirroredReply.detail, "ok")

        // 主控回合报错也必须镜像进事件流，避免用户无从察觉失败
        bareBridge.replyText = ""
        bareBridge.errorMessage = "上游请求超时"
        surface.submitResearchMessage("继续检索", on: bare)
        for _ in 0..<50 where bareBridge.sentInputs.count < 2 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        for _ in 0..<50 where bare.isBusy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let mirroredErr = try XCTUnwrap(bareStore.events.last { $0.kind == "turn_failed" })
        XCTAssertEqual(mirroredErr.actor, ResearchMemberDetail.coordinatorID)
        XCTAssertEqual(mirroredErr.detail, "上游请求超时")
        XCTAssertEqual(mirroredErr.verdict, "fail")

        // 带方向提交：创建科研会话、初始化运行目录并立即派发主控提示词
        surface.switchTo(main)
        surface.input = "/research Zero-shot Time Series Forecasting"
        surface.submit()

        XCTAssertEqual(center.researchSessions.count, 2)
        let research = try XCTUnwrap(center.researchSessions.last)
        XCTAssertEqual(research.role, .research)
        XCTAssertEqual(research.role.lane, "research")
        XCTAssertTrue(surface.selectedChat === research)
        XCTAssertTrue(center.chatSessions[0] === main, "主会话必须始终置顶且不被替换")
        XCTAssertEqual(center.chatSessions.filter { $0.role == .main }.count, 1)

        let runID = try XCTUnwrap(research.researchRunID)
        let store = try XCTUnwrap(research.researchStore)
        XCTAssertTrue(center.researchStore(for: runID) === store)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.boardFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.eventsFile.path))
        XCTAssertEqual(store.board.schemaVersion, 1)
        XCTAssertEqual(store.board.direction, "Zero-shot Time Series Forecasting")
        XCTAssertEqual(store.board.status, .running)

        let bridge = try XCTUnwrap(capturedBridges.last)
        for _ in 0..<50 where bridge.sentInputs.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(bridge.sentInputs.count, 1)
        guard case .text(let prompt) = bridge.sentInputs[0].first else {
            return XCTFail("首轮应派发文本提示词")
        }
        XCTAssertTrue(prompt.contains("coordinator.md"))
        XCTAssertTrue(prompt.contains(store.paths.runDirectory.path))
        XCTAssertTrue(prompt.contains("research_ablesci_watch.py"))
        XCTAssertTrue(prompt.contains("jobs_add"))
        for _ in 0..<50 where research.isBusy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testSlashAcceptPrefillsPartialResearchAndDirectlyOpensExactBareResearch() throws {
        let spec = try XCTUnwrap(SlashCommandSpec.all.first { $0.name == "research" })
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        center.researchRootOverride = tempRoot.appendingPathComponent("runs", isDirectory: true)
        center.researchAgentFactory = { _ in CapturingBridge() }
        let surface = SurfaceState(center: center)

        // 部分输入 /res 回车只预填 /research 留给用户继续填方向或再回车
        surface.input = "/res"
        surface.slashUpdate(for: surface.input)
        surface.slashSelection = try XCTUnwrap(surface.slashItems.firstIndex(of: .command(spec)))
        XCTAssertTrue(surface.slashAccept())
        XCTAssertEqual(surface.input, "/research ")
        XCTAssertEqual(center.researchSessions.count, 0)

        // 完整输入 /research 直接回车立即创建并切入科研工作区
        surface.input = "/research"
        surface.slashUpdate(for: surface.input)
        surface.slashSelection = try XCTUnwrap(surface.slashItems.firstIndex(of: .command(spec)))
        XCTAssertTrue(surface.slashAccept())
        XCTAssertEqual(center.researchSessions.count, 1)
        XCTAssertEqual(surface.selectedChat.role, .research)
        XCTAssertEqual(surface.selectedChat.displayTitle, "新科研会话")
    }

    // MARK: - ResearchRunStore 加载、事件解析与本机 PDF 吸收

    func testResearchRunStoreCreateLoadIngestAndProjections() throws {
        let runsRoot = tempRoot.appendingPathComponent("runs", isDirectory: true)
        let store = try ResearchRunStore.createRun(
            direction: "Retrieval-Augmented Time Series",
            runID: "20261209-ts-rag-a3f1",
            root: runsRoot,
            watch: false
        )

        XCTAssertEqual(store.board.runID, "20261209-ts-rag-a3f1")
        XCTAssertEqual(store.board.status, .running)
        XCTAssertEqual(store.board.currentStage, .stage0Literature)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.events[0].kind, "run_initialized")
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertTrue(store.limitations.isEmpty)
        XCTAssertNil(store.baselineReport)

        // 写入完整看板快照与各阶段产物，验证与引擎契约对齐
        let boardJSON = """
        {
          "schema_version": 1,
          "run_id": "20261209-ts-rag-a3f1",
          "direction": "Retrieval-Augmented Time Series",
          "status": "running",
          "current_stage": "stage_1_ideation",
          "started_at": "2026-12-09T14:00:00+08:00",
          "updated_at": "2026-12-09T14:25:00+08:00",
          "stages": {
            "stage_0": { "state": "done", "summary": "已精读 14/20 篇" },
            "stage_1": { "state": "running", "summary": "局限审核第 3 轮，查新排榜中" },
            "stage_2": { "state": "pending", "summary": "" }
          },
          "active_workers": [
            { "id": "novelty-checker", "role": "NoveltyChecker", "stage": "stage_1", "target": "DynaSpec-RAG", "state": "running", "detail": "对照 FreDF (2025)", "doc_ref": "01_ideation/ideas/idea-01.md" },
            { "id": "ablesci-watch", "role": "AbleSciWatcher", "stage": "stage_0", "target": "AS-88412", "state": "background", "detail": "每 3 分钟轮询" }
          ],
          "literature_stats": { "discovered": 68, "shortlisted": 20, "wiki_hit": 4, "oa_done": 11, "ablesci_pending": 2, "user_upload": 1, "cards_ready": 14 },
          "literature_items": [
            { "paper_id": "arxiv:2503.09142", "title": "TS-RAG", "year": 2025, "venue": "NeurIPS", "channel": "L1", "state": "indexed_wiki", "wiki_path": "wiki/sources/paper-ts-rag.md" }
          ],
          "selected_baseline": { "paper_id": "arxiv:2503.09142", "title": "TS-RAG", "code_url": "https://github.com/ts-rag/ts-rag", "status": "selected" },
          "ideas_summary": [
            { "id": "idea-01", "title": "DynaSpec-RAG", "addresses": ["L1", "L2"], "novelty_score": 8.6, "rank": 1, "status": "ranked", "doc_path": "01_ideation/ideas/idea-01.md" }
          ],
          "validation_summary": { "decision": "pending", "rounds_completed": 0 }
        }
        """
        try Data(boardJSON.utf8).write(to: store.paths.boardFile, options: .atomic)

        let limitationsJSON = """
        {
          "schema_version": 1,
          "baseline_paper_id": "arxiv:2503.09142",
          "rounds": 3,
          "verdict": "accept",
          "items": [
            { "id": "L1", "title": "边界阶跃跳变", "flaw": "整段拼接", "why": "起点不连续", "opportunity": "终点锚定", "round_accepted": 2, "verdict": "accept", "source_papers": ["arxiv:2503.09142"] }
          ]
        }
        """
        try Data(limitationsJSON.utf8).write(to: store.paths.limitationsFile, options: .atomic)

        let baselineJSON = """
        {
          "schema_version": 1,
          "paper_id": "arxiv:2503.09142",
          "title": "TS-RAG",
          "repo_url": "https://github.com/ts-rag/ts-rag",
          "branch": "baseline",
          "repro_cmd": "python run.py --subset",
          "metrics": { "ETTh1_MSE": 0.3557 },
          "status": "reproduced"
        }
        """
        try Data(baselineJSON.utf8).write(to: store.paths.baselineReportFile, options: .atomic)

        // 事件流尾部混入空行与半截脏行时应容错跳过
        let eventsText = """
        {"ts":"2026-12-09T14:00:00+08:00","seq":1,"stage":"system","actor":"coordinator","kind":"run_initialized","title":"初始化","detail":"TS-RAG","verdict":"","artifacts":["board.json"]}
        {"ts":"2026-12-09T14:20:00+08:00","seq":2,"stage":"stage_1","actor":"novelty-checker","kind":"idea_ranked","title":"完成查新","detail":"DynaSpec-RAG 8.6 分","verdict":"ranked","artifacts":["01_ideation/ideas/idea-01.md"]}

        {"truncated": true
        """
        try Data(eventsText.utf8).write(to: store.paths.eventsFile, options: .atomic)

        store.reload()

        XCTAssertEqual(store.board.currentStage, .stage1Ideation)
        XCTAssertEqual(store.activeStageID, .stage1)
        XCTAssertEqual(store.board.activeWorkers.count, 2)
        XCTAssertEqual(store.board.activeWorkers[0].state, .working, "running 别名应规范映射为 working")
        XCTAssertEqual(store.board.activeWorkers[1].state, .background)
        XCTAssertEqual(store.events.count, 2)
        XCTAssertEqual(store.limitations.count, 1)
        XCTAssertEqual(store.limitations[0].opportunity, "终点锚定")
        XCTAssertEqual(store.rankedIdeas.first?.noveltyScore, 8.6)
        XCTAssertEqual(store.effectiveBaseline?.metrics["ETTh1_MSE"], 0.3557)

        // 成员列表包含主控与全部在跑/后台成员，画布投影区分工作节点与后台监听节点
        XCTAssertEqual(store.members.first?.id, ResearchMemberDetail.coordinatorID)
        let noveltyMember = try XCTUnwrap(store.memberDetail(for: "novelty-checker"))
        XCTAssertEqual(noveltyMember.primaryDocPath, "01_ideation/ideas/idea-01.md")
        XCTAssertEqual(noveltyMember.traceEvents.count, 1)

        let canvas = store.canvasGraph
        XCTAssertEqual(canvas.workers.map(\.id), ["novelty-checker"])
        XCTAssertEqual(canvas.backgroundWatchers.map(\.id), ["ablesci-watch"])
        XCTAssertEqual(canvas.backgroundWatchers[0].edgeStyle, .waiting)
        let dispatch = canvas.asDispatchGraph()
        XCTAssertEqual(dispatch.hub.count, 1)
        XCTAssertEqual(dispatch.edges.count, 2)

        // 本机 PDF 拖入吸收：拷进 inbox、处理重名并追加事件
        let samplePDF = tempRoot.appendingPathComponent("sample.pdf")
        try Data("%PDF-1.4\nhello".utf8).write(to: samplePDF)
        let copied1 = try store.ingestLocalPDF(url: samplePDF)
        let copied2 = try store.ingestLocalPDF(url: samplePDF)
        XCTAssertEqual(copied1.lastPathComponent, "sample.pdf")
        XCTAssertEqual(copied2.lastPathComponent, "sample-2.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied2.path))
        XCTAssertEqual(store.events.last?.kind, "paper_acquired")
        XCTAssertEqual(store.events.last?.artifacts, ["inbox/sample-2.pdf"])

        // 路径越界拒绝
        XCTAssertNil(store.resolveArtifactURL("../../etc/passwd"))
        XCTAssertEqual(ResearchRunStore.discoverRunIDs(root: runsRoot), ["20261209-ts-rag-a3f1"])
    }

    // MARK: - RightPanelTab.Kind.researchMember 去重与会话间隔离

    func testRightPanelResearchMemberDedupeAndSessionIsolation() {
        let panel = RightPanelModel()
        let sharedDoc = tempRoot.appendingPathComponent("shared.md")
        let runADoc = tempRoot.appendingPathComponent("paper-a.md")
        let runBDoc = tempRoot.appendingPathComponent("paper-b.md")

        panel.open(.file(sharedDoc))
        XCTAssertEqual(panel.activeScope, .shared)
        XCTAssertEqual(panel.tabs.count, 1)

        // 进入科研会话 A：初始空白并收起，点成员与论文后展开并去重
        panel.switchScope(to: .research("run-a"))
        XCTAssertEqual(panel.activeScope, .research("run-a"))
        XCTAssertTrue(panel.tabs.isEmpty)
        XCTAssertTrue(panel.isCollapsed)

        panel.openResearchMember(runID: "run-a", memberID: "reader-1", title: "paper-reader-1")
        panel.openResearchMember(runID: "run-a", memberID: "reader-1", title: "paper-reader-1")
        XCTAssertEqual(panel.tabs.count, 1, "同 runID + memberID 应去重")
        XCTAssertFalse(panel.isCollapsed)
        XCTAssertEqual(panel.selectedTab?.displayName, "paper-reader-1")
        XCTAssertEqual(panel.selectedTab?.kind.dedupeKey, "research-member:run-a:reader-1")

        panel.openResearchFile(runID: "run-a", url: runADoc)
        XCTAssertEqual(panel.tabs.count, 2)
        let runASelected = panel.selectedID

        // 切到科研会话 B：完全隔离，看不到 A 的标签
        panel.switchScope(to: .research("run-b"))
        XCTAssertTrue(panel.tabs.isEmpty)
        panel.openResearchMember(runID: "run-b", memberID: "reader-1", title: "b-reader-1")
        panel.openResearchFile(runID: "run-b", url: runBDoc)
        XCTAssertEqual(panel.tabs.count, 2)
        XCTAssertEqual(panel.tabs[0].kind.dedupeKey, "research-member:run-b:reader-1")

        // 切回科研会话 A：恢复 A 原来的标签与选中项
        panel.switchScope(to: .research("run-a"))
        XCTAssertEqual(panel.tabs.count, 2)
        XCTAssertEqual(panel.selectedID, runASelected)
        XCTAssertFalse(panel.isCollapsed)

        // 切回普通会话：恢复共享标签
        panel.switchScope(to: .shared)
        XCTAssertEqual(panel.tabs.count, 1)
        XCTAssertEqual(panel.tabs[0].kind, .file(sharedDoc))

        // 关闭科研会话 A 作用域：清理其标签且不影响 B 与共享区
        panel.closeResearchScope("run-a")
        XCTAssertTrue(panel.tabs(for: .research("run-a")).isEmpty)
        XCTAssertEqual(panel.tabs(for: .research("run-b")).count, 2)
        XCTAssertEqual(panel.tabs(for: .shared).count, 1)
    }

    // MARK: - SessionRole.research 不变量与桥配置

    func testResearchSessionInvariantsAndMainPinnedAtTop() throws {
        let runsRoot = tempRoot.appendingPathComponent("runs", isDirectory: true)
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        let main = center.mainChat

        let r1 = try center.makeResearchSession(direction: "Topic A", runID: "run-1", root: runsRoot,
                                                agent: EchoAgentBridge(), watch: false)
        let r2 = try center.makeResearchSession(direction: "Topic B", runID: "run-2", root: runsRoot,
                                                agent: EchoAgentBridge(), watch: false)
        XCTAssertEqual(r2.role, .research)

        // 主会话始终唯一且位于索引 0，科研会话不占侧聊额度
        XCTAssertTrue(center.chatSessions[0] === main)
        XCTAssertEqual(center.chatSessions.filter { $0.role == .main }.count, 1)
        XCTAssertEqual(center.liveSideSessions.count, 0)
        XCTAssertEqual(center.researchSessions.map(\.researchRunID), ["run-1", "run-2"])
        XCTAssertFalse(r1.isUnused)
        XCTAssertEqual(r1.researchStageTag, "S0")

        // 有后台 watcher 在跑时阻止休眠并显示运行态状态点
        let activeBoard = """
        {
          "schema_version": 1, "run_id": "run-1", "direction": "Topic A",
          "status": "running", "current_stage": "stage_0_literature",
          "started_at": "2026-12-09T14:00:00+08:00", "updated_at": "2026-12-09T14:01:00+08:00",
          "stages": {},
          "active_workers": [
            { "id": "ablesci-watch", "role": "AbleSciWatcher", "stage": "stage_0", "target": "AS-1", "state": "background" }
          ],
          "literature_stats": {}, "literature_items": [], "ideas_summary": []
        }
        """
        try Data(activeBoard.utf8).write(to: try XCTUnwrap(r1.researchStore?.paths.boardFile), options: .atomic)
        r1.researchStore?.reload()
        XCTAssertTrue(r1.hasRunningBackgroundWork)
        XCTAssertFalse(r1.canHibernate)
        XCTAssertEqual(r1.dotState, .running)

        // 关闭科研会话回到主会话，且主会话永不可被关闭
        let surface = SurfaceState(center: center)
        surface.switchTo(r1)
        center.closeSession(r1)
        XCTAssertTrue(surface.selectedChat === main)
        XCTAssertEqual(center.researchSessions.map(\.researchRunID), ["run-2"])
        center.closeSession(main)
        XCTAssertTrue(center.chatSessions[0] === main)

        // 沙箱可写目录含 spaces 与 research；research 车道禁挂 island_jobs 保留其余核心能力
        let writableRoots = AppServerBridge.sandboxWritableRoots()
        XCTAssertTrue(writableRoots.contains(AppPaths.spacesRoot.path))
        XCTAssertTrue(writableRoots.contains(AppPaths.researchRoot.path))

        let features = AppServerBridge.islandToolFeatures(lane: "research")
        XCTAssertFalse(features.contains("island_jobs"))
        XCTAssertTrue(features.contains("island_terminal"))
        XCTAssertTrue(features.contains("island_memory"))
        XCTAssertTrue(features.contains("island_browser"))
    }

    func testResearchBoardReloadForwardsChangeToChatAndSurfaceForSidebarRefresh() async throws {
        let runsRoot = tempRoot.appendingPathComponent("runs", isDirectory: true)
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        let surface = SurfaceState(center: center)
        let research = try center.makeResearchSession(direction: "Sidebar Sync", runID: "run-sync", root: runsRoot,
                                                      agent: EchoAgentBridge(), watch: false)
        // 保持前台停在主会话，验证后台科研会话的看板更新能穿透转发到 SurfaceState
        XCTAssertTrue(surface.selectedChat === center.mainChat)

        var chatChanges = 0
        var surfaceChanges = 0
        let chatSub = research.objectWillChange.sink { chatChanges += 1 }
        let surfaceSub = surface.objectWillChange.sink { surfaceChanges += 1 }

        let updatedBoard = """
        {
          "schema_version": 1, "run_id": "run-sync", "direction": "Sidebar Sync",
          "status": "running", "current_stage": "stage_1_ideation",
          "started_at": "2026-12-09T14:00:00+08:00", "updated_at": "2026-12-09T14:15:00+08:00",
          "stages": { "stage_1": { "state": "running", "summary": "查新中" } },
          "active_workers": [
            { "id": "novelty-checker", "role": "NoveltyChecker", "stage": "stage_1", "target": "Idea-01", "state": "working" }
          ],
          "literature_stats": {}, "literature_items": [], "ideas_summary": []
        }
        """
        let store = try XCTUnwrap(research.researchStore)
        try Data(updatedBoard.utf8).write(to: store.paths.boardFile, options: .atomic)
        store.reload()

        for _ in 0..<40 where surfaceChanges == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertGreaterThan(chatChanges, 0)
        XCTAssertGreaterThan(surfaceChanges, 0)
        XCTAssertEqual(research.researchStageTag, "S1")
        XCTAssertEqual(research.dotState, .running)
        withExtendedLifetime((chatSub, surfaceSub)) {}
    }

    func testAppendEventRespectsBoardLockFileAndPreservesMonotonicSeq() throws {
        let runsRoot = tempRoot.appendingPathComponent("runs", isDirectory: true)
        let store = try ResearchRunStore.createRun(
            direction: "Lock Parity",
            runID: "run-lock",
            root: runsRoot,
            watch: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.lockFile.path))

        // 模拟外部进程先持有独占文件锁写入 seq=2，验证 appendEvent 等待锁释放后分配 seq=3
        let lockPath = store.paths.lockFile.path
        let eventsPath = store.paths.eventsFile.path
        let lockHeld = DispatchSemaphore(value: 0)
        let releaseStarted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let fd = open(lockPath, O_RDWR | O_CREAT, 0o644)
            guard fd >= 0 else { lockHeld.signal(); return }
            defer { close(fd) }
            _ = flock(fd, LOCK_EX)
            lockHeld.signal()
            usleep(60_000)
            let line = "{\"ts\":\"2026-12-09T14:01:00+08:00\",\"seq\":2,\"stage\":\"stage_0\",\"actor\":\"python-cli\",\"kind\":\"worker_spawned\",\"title\":\"external\",\"detail\":\"\",\"verdict\":\"\",\"artifacts\":[]}\n"
            let efd = open(eventsPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
            if efd >= 0 {
                line.withCString { ptr in _ = Darwin.write(efd, ptr, strlen(ptr)) }
                _ = Darwin.fsync(efd)
                close(efd)
            }
            releaseStarted.signal()
            _ = flock(fd, LOCK_UN)
        }

        lockHeld.wait()
        let appended = try store.appendEvent(
            stage: "stage_0",
            actor: "user",
            kind: "user_steered",
            title: "swift-event"
        )
        releaseStarted.wait()
        XCTAssertEqual(appended.seq, 3)
        XCTAssertEqual(store.events.map(\.seq), [1, 2, 3])
    }

    // MARK: - 启动持久化恢复与归档隔离

    func testRestoreResearchSessionsLoadsActiveRunsDormantSkipsArchivedAndResumesOnSend() async throws {
        let runsRoot = tempRoot.appendingPathComponent("persisted-runs", isDirectory: true)
        let firstCenter = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets-1")))
        firstCenter.researchRootOverride = runsRoot
        var firstBridges: [String: CapturingBridge] = [:]
        firstCenter.researchAgentFactory = { runID in
            let bridge = CapturingBridge()
            bridge.emittedThreadID = "th-\(runID)"
            firstBridges[runID] = bridge
            return bridge
        }
        let firstSurface = SurfaceState(center: firstCenter)

        let older = try firstCenter.makeResearchSession(direction: "Older Topic", runID: "20261209-older-a1b2",
                                                        root: runsRoot, watch: false)
        let newer = try firstCenter.makeResearchSession(direction: "Newer Topic", runID: "20261209-newer-c3d4",
                                                        root: runsRoot, watch: false)
        let archived = try firstCenter.makeResearchSession(direction: "Archived Topic", runID: "20261209-arch-e5f6",
                                                           root: runsRoot, watch: false)

        // 触发回合落盘 thread_id，并手动重命名 older、关闭归档 archived
        firstSurface.submitResearchMessage("开始调研旧课题", on: older)
        firstSurface.submitResearchMessage("开始调研新课题", on: newer)
        for _ in 0..<50 where older.isBusy || newer.isBusy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        older.setManualTitle("自定义旧课题名")
        firstCenter.closeSession(archived)

        // 覆写 updated_at 以明确区分时间先后
        func writeUpdatedAt(_ store: ResearchRunStore, iso: String) throws {
            var snap = store.board
            snap.updatedAt = iso
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(snap).write(to: store.paths.boardFile, options: .atomic)
        }
        try writeUpdatedAt(try XCTUnwrap(older.researchStore), iso: "2026-12-09T14:00:00+08:00")
        try writeUpdatedAt(try XCTUnwrap(newer.researchStore), iso: "2026-12-09T15:30:00+08:00")

        // 另外构造一个不含会话元数据的旧磁盘目录，验证缺省场景也能正常恢复
        let legacyStore = try ResearchRunStore.createRun(direction: "Legacy Disk Run", runID: "20261209-legacy-0001",
                                                         root: runsRoot, watch: false)
        try writeUpdatedAt(legacyStore, iso: "2026-12-09T13:00:00+08:00")
        try? FileManager.default.removeItem(at: legacyStore.paths.sessionMetaFile)

        // 新建干净 SessionCenter 模拟重启 WAI
        let restarted = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets-2")))
        restarted.researchRootOverride = runsRoot
        var restoredBridges: [String: CapturingBridge] = [:]
        restarted.researchAgentFactory = { runID in
            let b = CapturingBridge()
            restoredBridges[runID] = b
            return b
        }
        restarted.restoreResearchSessions(watch: false)

        // 主会话始终置顶且唯一；已归档课题被跳过；其余按 updated_at 倒序恢复为休眠态
        XCTAssertTrue(restarted.chatSessions[0].role == .main)
        XCTAssertEqual(restarted.chatSessions.filter { $0.role == .main }.count, 1)
        XCTAssertEqual(restarted.researchSessions.map(\.researchRunID),
                       ["20261209-newer-c3d4", "20261209-older-a1b2", "20261209-legacy-0001"])

        let restoredNewer = try XCTUnwrap(restarted.researchSession(forRunID: "20261209-newer-c3d4"))
        let restoredOlder = try XCTUnwrap(restarted.researchSession(forRunID: "20261209-older-a1b2"))
        let restoredLegacy = try XCTUnwrap(restarted.researchSession(forRunID: "20261209-legacy-0001"))

        XCTAssertTrue(restoredNewer.isDormant)
        XCTAssertEqual(restoredNewer.dotState, .dormant)
        XCTAssertEqual(restoredNewer.threadID, "th-20261209-newer-c3d4")
        XCTAssertEqual(restoredOlder.displayTitle, "自定义旧课题名")
        XCTAssertFalse(try XCTUnwrap(restoredNewer.researchStore?.events).isEmpty)
        XCTAssertNil(restoredLegacy.threadID)

        // 仅选中浏览时保持休眠不拉起线程；发言时才唤醒并 resume 原 thread_id
        let surface = SurfaceState(center: restarted)
        surface.switchTo(restoredNewer)
        XCTAssertTrue(restoredNewer.isDormant)
        XCTAssertTrue(try XCTUnwrap(restoredBridges["20261209-newer-c3d4"]).resumedThreadIDs.isEmpty)

        surface.submitResearchMessage("继续推进 Stage 1", on: restoredNewer)
        let newerBridge = try XCTUnwrap(restoredBridges["20261209-newer-c3d4"])
        for _ in 0..<50 where newerBridge.sentInputs.isEmpty || restoredNewer.isBusy {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(restoredNewer.isDormant)
        XCTAssertEqual(newerBridge.resumedThreadIDs, ["th-20261209-newer-c3d4"])
    }

    // MARK: - 蒸馏模型默认配置、记忆隔离与中断态收敛

    func testResearchDefaultsToDistillModelAndFallsBackWhenUnset() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "wai.research.distill.\(UUID().uuidString)"))
        let fallback = ModelPosture(model: "chat-default-model", effort: "medium", wireApi: "chat", providerID: nil)

        // 未配置蒸馏模型时回退到对话模型姿态
        XCTAssertEqual(ModelPosture.distillTemplate(fallback: fallback, defaults: suite), fallback)

        // 配置独立蒸馏提供商后优先采用蒸馏模型、协议与强度
        let distillProvider = ModelProvider(
            name: "DistillGW",
            baseURL: "https://distill.example/v1",
            wireApi: "anthropic",
            anthropicBeta: "prompt-caching-2024-07-31",
            models: ["claude-opus-5"],
            enabled: ["claude-opus-5"]
        )
        ModelProviderStore.save([distillProvider], defaults: suite)
        suite.set(distillProvider.id.uuidString, forKey: SettingsKeys.distillProviderID)
        suite.set("claude-opus-5", forKey: SettingsKeys.distillModel)
        suite.set("high", forKey: SettingsKeys.distillEffort)
        ModelRoles.sync(defaults: suite)

        let resolved = ModelPosture.distillTemplate(fallback: fallback, defaults: suite)
        XCTAssertEqual(resolved.providerID, distillProvider.id)
        XCTAssertEqual(resolved.model, "claude-opus-5")
        XCTAssertEqual(resolved.wireApi, "anthropic")
        XCTAssertEqual(resolved.effort, "high")

        // 旧版直填 distillBaseURL（无 providerID）也可通过 researchDefault 正确解析端点
        let legacySuite = try XCTUnwrap(UserDefaults(suiteName: "wai.research.legacy.\(UUID().uuidString)"))
        legacySuite.set("https://legacy-distill.example/v1", forKey: SettingsKeys.distillBaseURL)
        legacySuite.set("gemini-2.5-pro", forKey: SettingsKeys.distillModel)
        legacySuite.set("chat", forKey: SettingsKeys.distillWireApi)
        let legacyPosture = ModelPosture.distillTemplate(fallback: fallback, defaults: legacySuite)
        XCTAssertEqual(legacyPosture.model, "gemini-2.5-pro")
        XCTAssertEqual(legacyPosture.wireApi, "chat")
        let legacyCfg = AppServerBridge.Config.researchDefault(posture: legacyPosture, defaults: legacySuite)
        XCTAssertEqual(legacyCfg.baseURL, "https://legacy-distill.example/v1")
        XCTAssertEqual(legacyCfg.model, "gemini-2.5-pro")
    }

    func testResearchSessionDisablesPersonalMemoryAndUsesSpecialistRoleInstructions() throws {
        let runsRoot = tempRoot.appendingPathComponent("isolation-runs", isDirectory: true)
        let bridge = AppServerBridge(config: .devDefault())
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        let research = try center.makeResearchSession(direction: "Sparse Attention", runID: "run-iso",
                                                      root: runsRoot, agent: bridge, watch: false)

        XCTAssertFalse(research.memoryEnabled)
        XCTAssertFalse(AppServerBridge.memoryInjectionEnabled(lane: "research", globalInjects: true))
        XCTAssertTrue(AppServerBridge.memoryInjectionEnabled(lane: "main", globalInjects: true))
        XCTAssertEqual(bridge.effectiveDeveloperInstructions, AppServerBridge.researchRole)
        XCTAssertTrue(bridge.effectiveDeveloperInstructions?.contains("科研") == true)
    }

    func testDormantOrIdleResearchSessionDowngradesStaleWorkingCoordinatorAndWorkers() throws {
        let runsRoot = tempRoot.appendingPathComponent("stale-runs", isDirectory: true)
        let store = try ResearchRunStore.createRun(direction: "Stale Check", runID: "run-stale",
                                                   root: runsRoot, watch: false)
        let staleBoard = """
        {
          "schema_version": 1, "run_id": "run-stale", "direction": "Stale Check",
          "status": "running", "current_stage": "stage_0_literature",
          "started_at": "2026-12-10T10:00:00+08:00", "updated_at": "2026-12-10T10:05:00+08:00",
          "stages": { "stage_0": { "state": "running", "summary": "精读中" } },
          "active_workers": [
            { "id": "reader-01", "role": "PaperReader", "stage": "stage_0", "target": "Paper A", "state": "working" },
            { "id": "ablesci-watch", "role": "AbleSciWatcher", "stage": "stage_0", "target": "AS-1", "state": "background" }
          ],
          "literature_stats": {}, "literature_items": [], "ideas_summary": []
        }
        """
        try Data(staleBoard.utf8).write(to: store.paths.boardFile, options: .atomic)
        store.reload()

        // 活跃回合中：主控与工作节点均为 working，后台监听为 background
        let liveGraph = store.canvasGraph(isBusy: true, isDormant: false, hasBackgroundExec: true)
        XCTAssertEqual(liveGraph.hub.state, .working)
        XCTAssertEqual(liveGraph.workers.first?.state, .working)
        XCTAssertEqual(liveGraph.backgroundWatchers.first?.state, .background)

        // 重启休眠态：即使磁盘遗留 running，主控与全部陈旧节点均降为 waiting
        let dormantGraph = store.canvasGraph(isBusy: false, isDormant: true, hasBackgroundExec: false)
        XCTAssertEqual(dormantGraph.hub.state, .waiting)
        XCTAssertTrue(dormantGraph.hub.subtitle.contains("已暂停"))
        XCTAssertEqual(dormantGraph.workers.first?.state, .waiting)
        XCTAssertEqual(dormantGraph.workers.first?.edgeStyle, .resting)
        XCTAssertEqual(dormantGraph.backgroundWatchers.first?.state, .waiting)
        let dormantMembers = store.members(isBusy: false, isDormant: true, hasBackgroundExec: false)
        XCTAssertEqual(dormantMembers.first?.state, .waiting)
        XCTAssertEqual(dormantMembers.first(where: { $0.id == "reader-01" })?.state, .waiting)

        // 活跃进程但空闲且无后台命令：主控与陈旧工作节点也降为 waiting
        let idleGraph = store.canvasGraph(isBusy: false, isDormant: false, hasBackgroundExec: false)
        XCTAssertEqual(idleGraph.hub.state, .waiting)
        XCTAssertEqual(idleGraph.workers.first?.state, .waiting)
    }

    func testAbortedResearchTurnMarksBoardPausedAndAppendsInterruptedEvent() async throws {
        struct HangingBridge: AgentBridge {
            func reply(to message: String) -> AsyncStream<AgentEvent> {
                AsyncStream { continuation in
                    continuation.onTermination = { _ in }
                }
            }
        }

        let runsRoot = tempRoot.appendingPathComponent("abort-runs", isDirectory: true)
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        let research = try center.makeResearchSession(direction: "Abort Test", runID: "run-abort",
                                                      root: runsRoot, agent: HangingBridge(), watch: false)
        let store = try XCTUnwrap(research.researchStore)
        let runningBoard = """
        {
          "schema_version": 1, "run_id": "run-abort", "direction": "Abort Test",
          "status": "running", "current_stage": "stage_0_literature",
          "started_at": "2026-12-10T10:00:00+08:00", "updated_at": "2026-12-10T10:01:00+08:00",
          "stages": { "stage_0": { "state": "running", "summary": "精读中" } },
          "active_workers": [
            { "id": "reader-01", "role": "PaperReader", "stage": "stage_0", "target": "Paper A", "state": "working" }
          ],
          "literature_stats": {}, "literature_items": [], "ideas_summary": []
        }
        """
        try Data(runningBoard.utf8).write(to: store.paths.boardFile, options: .atomic)
        store.reload()

        let surface = SurfaceState(center: center)
        surface.switchTo(research)
        surface.submitResearchMessage("继续检索", on: research)
        XCTAssertTrue(research.isBusy)

        center.cancel(research)

        XCTAssertFalse(research.isBusy)
        XCTAssertEqual(store.board.status, .paused)
        XCTAssertEqual(store.board.activeWorkers.first?.state, .waiting)
        let interrupted = try XCTUnwrap(store.events.last { $0.kind == "turn_interrupted" })
        XCTAssertEqual(interrupted.actor, ResearchMemberDetail.coordinatorID)
        XCTAssertEqual(interrupted.verdict, "paused")
    }

    // MARK: - 异构指标容错解码、终态收敛与核心评测指标格式化

    func testCompletedGoToFullExperimentBoardWithHeterogeneousMetricsDecodesAndSettlesCleanly() throws {
        let runsRoot = tempRoot.appendingPathComponent("completed-go-runs", isDirectory: true)
        let center = SessionCenter(botCluster: BotCluster(directory: tempRoot.appendingPathComponent("tickets")))
        let chat = try center.makeResearchSession(direction: "Low-Light Enhancement", runID: "20261209-topic-dd0b",
                                                  root: runsRoot, agent: EchoAgentBridge(), watch: false)
        let store = try XCTUnwrap(chat.researchStore)

        // 复现真实终态看板结构：best_metrics 混含字符串字段、go_to_full_experiment 裁决与 Stage 1 备选提案
        let boardJSON = """
        {
          "schema_version": 1,
          "run_id": "20261209-topic-dd0b",
          "direction": "Low-Light Enhancement",
          "status": "completed",
          "current_stage": "completed",
          "started_at": "2026-12-09T17:00:00+08:00",
          "updated_at": "2026-12-09T18:10:00+08:00",
          "stages": {
            "stage_0": { "state": "done", "summary": "已精读 18 篇" },
            "stage_1": { "state": "done", "summary": "提出 3 份方案并排榜" },
            "stage_2": { "state": "done", "summary": "子集验证通过：GO" }
          },
          "active_workers": [
            { "id": "subset-engineer", "role": "SubsetEngineer", "stage": "stage_2", "target": "idea-01", "state": "working" },
            { "id": "spec-auditor", "role": "SpecAuditor", "stage": "stage_2", "target": "idea-01", "state": "done" }
          ],
          "literature_stats": { "discovered": 42, "shortlisted": 18, "wiki_hit": 2, "oa_done": 16, "ablesci_pending": 0, "user_upload": 0, "cards_ready": 18 },
          "literature_items": [],
          "selected_baseline": {
            "paper_id": "arxiv:2401.00001",
            "title": "RetinexFormer",
            "branch": "baseline",
            "status": "reproduced",
            "metrics": {
              "seed": 42,
              "batch_size": 4,
              "crop_size": 256,
              "train_iters": 534,
              "active_wall_time_sec": 312.5,
              "est_total_params_m": 1.61,
              "val_psnr": 17.48,
              "val_ssim": 0.71,
              "val_lpips": 0.18,
              "branch": "baseline"
            }
          },
          "ideas_summary": [
            {
              "id": "idea-01",
              "title": "FreqAnchor-Retinex",
              "novelty_score": 8.8,
              "rank": 1,
              "status": "validated_good",
              "branch": "idea-01-r2",
              "verdict": "good",
              "metrics": { "psnr": "18.12", "ssim": 0.74, "note": "best round" }
            },
            {
              "id": "idea-02",
              "title": "Backup Spectral Prior",
              "novelty_score": 7.9,
              "rank": 2,
              "status": "recommended_top2"
            },
            {
              "id": "idea-03",
              "title": "Unexplored Candidate",
              "novelty_score": 7.1,
              "rank": 3,
              "status": "candidate"
            }
          ],
          "validation_summary": {
            "decision": "go_to_full_experiment",
            "selected_idea_id": "idea-01",
            "baseline_metrics": { "psnr": 17.48, "ssim": 0.71, "tag": "base" },
            "best_metrics": { "psnr": 18.12, "ssim": 0.74, "lpips": 0.16, "branch": "idea-01-r2", "commit": "7732f872" },
            "delta_summary": "PSNR +0.64 / SSIM +0.03",
            "rounds_completed": 2,
            "critic_verdict": "Good",
            "spec_audit": "PASS",
            "report_path": "02_subset_validation/go_nogo_report.md",
            "summary": "推荐进入全量深度实验"
          }
        }
        """
        try Data(boardJSON.utf8).write(to: store.paths.boardFile, options: .atomic)
        store.reload()

        // 1. 异构 metrics 完整容错解码，不丢失合法数值与字符串数值
        XCTAssertEqual(store.board.status, .completed)
        XCTAssertEqual(store.board.currentStage, .completed)
        let validation = try XCTUnwrap(store.board.validationSummary)
        XCTAssertTrue(validation.isGo)
        XCTAssertFalse(validation.isNoGo)
        XCTAssertEqual(validation.displayDecisionBadge, "GO · PASS")
        XCTAssertEqual(validation.rowState(isSessionActive: false), .done)
        XCTAssertEqual(validation.bestMetrics["psnr"], 18.12)
        XCTAssertEqual(validation.bestMetrics["lpips"], 0.16)
        XCTAssertNil(validation.bestMetrics["branch"])
        XCTAssertEqual(store.rankedIdeas.first?.metrics["psnr"], 18.12)

        // 2. 终态会话绝不再显示蓝色 running，阶段短标恒为 GO
        XCTAssertFalse(store.hasActiveBackgroundWorkers)
        XCTAssertEqual(chat.researchStageTag, "GO")
        XCTAssertNotEqual(chat.dotState, .running)
        XCTAssertEqual(store.activeStageID, .stage2)

        // 3. 画布与成员表在终态下不含任何 working 节点
        let members = store.members(isBusy: false, isDormant: false, hasBackgroundExec: false)
        XCTAssertTrue(members.allSatisfy { $0.state != .working })
        XCTAssertEqual(members.first?.state, .done)
        let canvas = store.canvasGraph(isBusy: false, isDormant: false, hasBackgroundExec: false)
        XCTAssertTrue(canvas.allNodes.allSatisfy { $0.state != .working })
        XCTAssertEqual(canvas.hub.state, .done)

        // 4. Stage 2 过滤掉仅停留在 Stage 1 的候选/备选提案，且未知状态绝不回落成 working
        let validatedIdeas = store.rankedIdeas.filter(\.hasSubsetValidation)
        XCTAssertEqual(validatedIdeas.map(\.id), ["idea-01"])
        XCTAssertEqual(validatedIdeas[0].stage2RowState(isSessionActive: false), .done)
        XCTAssertEqual(store.rankedIdeas[1].stage1RowState, .done)
        XCTAssertEqual(store.rankedIdeas[2].stage1RowState, .waiting)
        XCTAssertEqual(store.rankedIdeas[2].stage2RowState(isSessionActive: true), .waiting)

        // 5. 核心指标格式化过滤超参键，输出清晰评测指标
        let baseline = try XCTUnwrap(store.effectiveBaseline)
        XCTAssertEqual(baseline.rowState(isSessionActive: false), .done)
        let formatted = ResearchMetricsFormatter.formatSummary(baseline.metrics)
        XCTAssertEqual(formatted, "PSNR 17.48 · SSIM 0.71 · LPIPS 0.18")
    }
}
