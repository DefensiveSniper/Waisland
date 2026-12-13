import AppKit
import SwiftUI
import XCTest
@testable import Waisland

@MainActor
final class ResearchWorkspaceUITests: XCTestCase {
    func testSidebarKeepsMainSessionPinnedAboveResearchSessions() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-sidebar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)
        let suite = "wai.test.research.sidebar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.researchRootOverride = researchRoot
        center.researchAgentFactory = { _ in EchoAgentBridge() }
        let r1 = try center.makeResearchSession(direction: "零样本时序检索增强", runID: "20261209-ts-a", root: researchRoot, watch: false)
        let r2 = try center.makeResearchSession(direction: "视觉 Transformer OOD", runID: "20261209-ood-b", root: researchRoot, watch: false)
        _ = (r1, r2)

        let now = Date()
        let closed = SideChatHistory.fixed([
            .init(id: "side-1", title: "普通侧聊 1", lastActivityAt: now),
            .init(id: "side-2", title: "普通侧聊 2", lastActivityAt: now.addingTimeInterval(-60)),
        ])

        let surface = SurfaceState(center: center)
        let navigation = DesktopNavigation()
        let sidebar = DesktopSidebarNSView(
            surface: surface,
            navigation: navigation,
            services: DesktopServices(sideChats: closed),
            rootView: nil,
            pins: SideChatPins(defaults: defaults),
            archive: SideChatArchive(defaults: defaults),
            openInIsland: { _ in }
        )
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 700)
        sidebar.refreshHistory()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        sidebar.layoutSubtreeIfNeeded()

        let mainFrame = sidebar.mainRowFrameForTesting
        let resHeader = sidebar.researchHeaderFrameForTesting
        let resArea = sidebar.researchAreaFrameForTesting
        let scrollArea = sidebar.scrollAreaFrameForTesting

        XCTAssertGreaterThan(mainFrame.height, 0)
        XCTAssertGreaterThan(resHeader.height, 0)
        XCTAssertGreaterThan(resArea.height, 0)
        XCTAssertLessThanOrEqual(mainFrame.maxY, resHeader.minY, "主会话必须始终置顶在科研会话之上")
        XCTAssertLessThanOrEqual(resHeader.maxY, resArea.minY)
        XCTAssertLessThanOrEqual(resArea.maxY, scrollArea.minY)

        let rowFrames = sidebar.researchRowFramesForTesting
        XCTAssertEqual(rowFrames.count, 2)
        for (_, frame) in rowFrames {
            XCTAssertGreaterThanOrEqual(frame.minY, mainFrame.maxY, "任何科研会话不得高于主会话")
        }
    }

    func testDesktopRootMountsPureAppKitResearchWorkspaceAndIsolatesRightPanel() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-root-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)

        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.researchRootOverride = researchRoot
        center.researchAgentFactory = { _ in EchoAgentBridge() }
        let runA = try center.makeResearchSession(direction: "课题 A", runID: "20261209-run-a", root: researchRoot, watch: false)
        let runB = try center.makeResearchSession(direction: "课题 B", runID: "20261209-run-b", root: researchRoot, watch: false)

        let surface = SurfaceState(center: center)
        surface.switchTo(runA)
        let navigation = DesktopNavigation()
        navigation.page = .session

        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        root.layoutSubtreeIfNeeded()

        guard let workspace = findView(ResearchWorkspaceNSView.self, in: root) else {
            return XCTFail("科研会话应挂载 ResearchWorkspaceNSView")
        }
        XCTAssertNil(findView(DesktopSessionPaneNSView.self, in: root))
        XCTAssertFalse(containsHostingView(in: workspace), "ResearchWorkspaceNSView 不得包含 NSHostingView")
        XCTAssertEqual(navigation.rightPanel.activeScope, .research("20261209-run-a"))

        // 标签切换：Overview -> Board -> Members
        XCTAssertEqual(workspace.activeTabForTesting, .overview)
        workspace.selectTab(.board)
        XCTAssertEqual(workspace.activeTabForTesting, .board)
        workspace.selectTab(.members)
        XCTAssertEqual(workspace.activeTabForTesting, .members)

        // 右栏打开成员详情：纯 AppKit 视图且会话间隔离
        navigation.rightPanel.openResearchMember(runID: "20261209-run-a", memberID: "coordinator", title: "coordinator")
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        root.layoutSubtreeIfNeeded()
        guard let detailView = findView(ResearchMemberDetailNSView.self, in: root) else {
            return XCTFail("右侧面板应挂载 ResearchMemberDetailNSView")
        }
        XCTAssertFalse(containsHostingView(in: detailView), "ResearchMemberDetailNSView 不得包含 NSHostingView")

        // 切到课题 B 时右侧面板切换到 run-b 独立作用域
        surface.switchTo(runB)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(navigation.rightPanel.activeScope, .research("20261209-run-b"))
        XCTAssertTrue(navigation.rightPanel.tabs.isEmpty)

        // 切回主会话时恢复普通会话视图与共享作用域
        surface.switchTo(center.mainChat)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(navigation.rightPanel.activeScope, .shared)
        XCTAssertNotNil(findView(DesktopSessionPaneNSView.self, in: root))
    }

    func testBareResearchWorkspaceEmptyDirectionFallbacks() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-bare-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)

        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.researchRootOverride = researchRoot
        center.researchAgentFactory = { _ in EchoAgentBridge() }
        let bare = try center.makeResearchSession(direction: "", runID: "20261209-bare-a1", root: researchRoot, watch: false)

        let surface = SurfaceState(center: center)
        surface.switchTo(bare)
        let navigation = DesktopNavigation()
        navigation.page = .session

        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        root.layoutSubtreeIfNeeded()

        guard let workspace = findView(ResearchWorkspaceNSView.self, in: root) else {
            return XCTFail("无参科研会话应挂载 ResearchWorkspaceNSView")
        }
        XCTAssertEqual(workspace.runTitleTextForTesting, "新科研会话")
        XCTAssertTrue(workspace.steeringPlaceholderForTesting.contains("聊聊你想探索的科研方向"))
        XCTAssertEqual(workspace.activeTabForTesting, .overview)

        workspace.submitSteeringForTesting("想探索轻量级视觉语言模型的测试时自适应")
        XCTAssertEqual(workspace.activeTabForTesting, .board)
    }

    func testRestoredDormantResearchSessionStaysBelowMainAndMountsCleanly() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-dormant-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)
        let suite = "wai.test.research.dormant.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // 先落盘一个科研课题，再模拟重启后的全新 SessionCenter 恢复为休眠科研会话
        let seedCenter = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        seedCenter.researchRootOverride = researchRoot
        seedCenter.researchAgentFactory = { _ in EchoAgentBridge() }
        let seeded = try seedCenter.makeResearchSession(
            direction: "持久化恢复课题",
            runID: "20261209-restored-1",
            root: researchRoot,
            watch: false
        )
        try seeded.researchStore?.appendEvent(
            stage: ResearchStageID.stage0.rawValue,
            actor: "coordinator",
            kind: "coordinator_reply",
            title: "阶段汇报",
            detail: "已完成初筛并写入磁盘记录"
        )

        let freshCenter = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        freshCenter.researchRootOverride = researchRoot
        freshCenter.researchAgentFactory = { _ in EchoAgentBridge() }
        freshCenter.restoreResearchSessions(root: researchRoot, watch: false)

        guard let restored = freshCenter.researchSession(forRunID: "20261209-restored-1") else {
            return XCTFail("重启后应从磁盘恢复休眠科研会话")
        }
        XCTAssertTrue(restored.isDormant)
        XCTAssertEqual(restored.dotState, .dormant)

        let surface = SurfaceState(center: freshCenter)
        let navigation = DesktopNavigation()
        let sidebar = DesktopSidebarNSView(
            surface: surface,
            navigation: navigation,
            services: DesktopServices(sideChats: .fixed([])),
            rootView: nil,
            pins: SideChatPins(defaults: defaults),
            archive: SideChatArchive(defaults: defaults),
            openInIsland: { _ in }
        )
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 700)
        sidebar.refreshHistory()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        sidebar.layoutSubtreeIfNeeded()

        let mainFrame = sidebar.mainRowFrameForTesting
        let resHeader = sidebar.researchHeaderFrameForTesting
        let rowFrames = sidebar.researchRowFramesForTesting
        XCTAssertEqual(rowFrames.count, 1)
        XCTAssertLessThanOrEqual(mainFrame.maxY, resHeader.minY, "休眠恢复的科研会话也必须排在主会话之下")
        for (_, frame) in rowFrames {
            XCTAssertGreaterThanOrEqual(frame.minY, mainFrame.maxY)
        }

        // 点击选中休眠科研会话：只读展示磁盘上的 Overview / Board / Members，不提前唤醒进程
        surface.switchTo(restored)
        navigation.page = .session
        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        root.layoutSubtreeIfNeeded()

        guard let workspace = findView(ResearchWorkspaceNSView.self, in: root) else {
            return XCTFail("点击休眠恢复的科研会话应挂载 ResearchWorkspaceNSView")
        }
        XCTAssertEqual(workspace.runTitleTextForTesting, "持久化恢复课题")
        XCTAssertTrue(restored.isDormant, "只读浏览休眠科研会话不得提前唤醒")
        XCTAssertEqual(workspace.canvasHubStateForTesting, .waiting)
        XCTAssertTrue(workspace.canvasHubSubtitleForTesting?.contains("已暂停") == true)
        workspace.selectTab(.board)
        XCTAssertEqual(workspace.activeTabForTesting, .board)
        workspace.selectTab(.members)
        XCTAssertEqual(workspace.activeTabForTesting, .members)
    }

    func testDormantAndIdleResearchSessionWithStaleRunningBoardNeverRendersCoordinatorWorking() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-stale-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)
        let runID = "20261210-stale-running"
        let paths = ResearchRunPaths(runID: runID, root: researchRoot)
        try FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)

        // 写入带陈旧 running/working/background 状态的 board.json，模拟强退或中断后重启恢复
        let now = Date()
        let ts = ResearchTimestamp.format(now)
        var staleBoard = ResearchBoardSnapshot.initial(runID: runID, direction: "陈旧运行态降级验证", now: now)
        staleBoard.status = .running
        staleBoard.activeWorkers = [
            ResearchWorker(
                id: "paper-reader-1",
                role: "Map · 单篇精读",
                stage: ResearchStageID.stage0.rawValue,
                target: "精读样例论文",
                state: .working,
                detail: "抽取局限中",
                docRef: nil,
                startedAt: ts,
                updatedAt: ts
            ),
            ResearchWorker(
                id: "ablesci-watch",
                role: "后台进程",
                stage: ResearchStageID.stage0.rawValue,
                target: "轮询应助",
                state: .background,
                detail: "AS-10001",
                docRef: nil,
                startedAt: ts,
                updatedAt: ts
            ),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(staleBoard).write(to: paths.boardFile, options: .atomic)

        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.researchRootOverride = researchRoot
        center.researchAgentFactory = { _ in EchoAgentBridge() }
        center.restoreResearchSessions(root: researchRoot, watch: false)

        guard let chat = center.researchSession(forRunID: runID) else {
            return XCTFail("应从磁盘恢复休眠科研会话")
        }
        XCTAssertTrue(chat.isDormant)

        let surface = SurfaceState(center: center)
        surface.switchTo(chat)
        let navigation = DesktopNavigation()
        navigation.page = .session
        navigation.rightPanel.openResearchMember(runID: runID, memberID: "coordinator", title: "coordinator")

        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        root.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))

        guard let workspace = findView(ResearchWorkspaceNSView.self, in: root),
              let detailView = findView(ResearchMemberDetailNSView.self, in: root) else {
            return XCTFail("应同时挂载科研工作区与右侧主控详情")
        }

        // 休眠态：Coordinator 与陈旧子智能体均降级为 waiting，不启画布动画
        XCTAssertEqual(workspace.canvasHubStateForTesting, .waiting)
        XCTAssertTrue(workspace.canvasHubSubtitleForTesting?.contains("已暂停") == true)
        XCTAssertEqual(workspace.canvasWorkerStatesForTesting["paper-reader-1"], .waiting)
        XCTAssertEqual(workspace.canvasWorkerStatesForTesting["ablesci-watch"], .waiting)
        XCTAssertFalse(workspace.canvasIsAnimatingForTesting)
        XCTAssertEqual(detailView.memberStateForTesting, .waiting)

        // 唤醒并进入实时运行轮：Coordinator 与在跑子智能体恢复 working
        chat.isDormant = false
        chat.isBusy = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(workspace.canvasHubStateForTesting, .working)
        XCTAssertEqual(workspace.canvasWorkerStatesForTesting["paper-reader-1"], .working)
        XCTAssertEqual(detailView.memberStateForTesting, .working)

        // 轮次空闲结束且无后台命令：立即回落为 waiting
        chat.isBusy = false
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(workspace.canvasHubStateForTesting, .waiting)
        XCTAssertTrue(workspace.canvasHubSubtitleForTesting?.contains("已暂停") == true)
        XCTAssertEqual(detailView.memberStateForTesting, .waiting)
    }

    func testCompletedGoRunRendersSettledDoneStatesCleanMetricsAndSidebarGoTag() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-res-completed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)
        let suite = "wai.test.research.completed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let runID = "20261209-topic-dd0b"
        let paths = ResearchRunPaths(runID: runID, root: researchRoot)
        try FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)

        // 构造真实落盘形态：best_metrics 含非数值字符串、go_to_full_experiment 裁决与 Stage-1 备选提案
        let rawBoardJSON = """
        {
          "schema_version": 1,
          "run_id": "\(runID)",
          "direction": "低光照图像增强子集验证",
          "status": "completed",
          "current_stage": "completed",
          "started_at": "2026-12-09T09:00:00Z",
          "updated_at": "2026-12-09T10:20:00Z",
          "stages": {
            "stage_0": { "state": "done", "summary": "6 篇已入 Wiki" },
            "stage_1": { "state": "done", "summary": "3 条局限 · 3 个提案" },
            "stage_2": { "state": "running", "summary": "GO：子集验证显著提升" }
          },
          "active_workers": [
            { "id": "runner-1", "role": "ExperimentRunner", "stage": "stage_2", "target": "运行子集评测", "state": "working", "detail": "done" },
            { "id": "ablesci-watch", "role": "后台进程", "stage": "stage_0", "target": "轮询应助", "state": "background", "detail": "idle" }
          ],
          "selected_baseline": {
            "paper_id": "arxiv:2401.00001",
            "title": "RetinexFormer",
            "branch": "baseline/retinex",
            "repro_cmd": "python eval.py",
            "status": "reproduced",
            "metrics": {
              "seed": 42,
              "batch_size": 4,
              "crop_size": 256,
              "train_iters": 534,
              "active_wall_time_sec": 182.5,
              "est_total_params_m": 1.61,
              "psnr": 17.48,
              "ssim": 0.71,
              "lpips": 0.18
            }
          },
          "ideas_summary": [
            {
              "id": "idea-01",
              "title": "频域门控增强",
              "summary": "低频稳态 + 高频去噪",
              "rank": 1,
              "novelty_score": 8.7,
              "status": "validated_good",
              "branch": "idea-01-r2",
              "verdict": "good",
              "metrics": { "psnr": 18.62, "ssim": 0.76, "train_iters": 534 }
            },
            {
              "id": "idea-02",
              "title": "跨尺度注意力备选",
              "summary": "Stage-1 Top2 备选未进子集验证",
              "rank": 2,
              "novelty_score": 8.1,
              "status": "recommended_top2"
            },
            {
              "id": "idea-03",
              "title": "轻量色度校准备选",
              "summary": "Stage-1 候选未进子集验证",
              "rank": 3,
              "novelty_score": 7.4,
              "status": "candidate"
            }
          ],
          "validation_summary": {
            "decision": "go_to_full_experiment",
            "selected_idea_id": "idea-01",
            "baseline_metrics": { "psnr": 17.48, "ssim": 0.71, "lpips": 0.18 },
            "best_metrics": { "psnr": 18.62, "ssim": 0.76, "lpips": 0.14, "branch": "idea-01-r2", "commit": "7732f872" },
            "delta_summary": "PSNR +1.14 / SSIM +0.05",
            "rounds_completed": 2,
            "critic_verdict": "good",
            "spec_audit": "pass",
            "report_path": "02_subset_validation/go_nogo_report.md",
            "summary": "GO · 子集评测全指标超越基线"
          }
        }
        """
        try rawBoardJSON.write(to: paths.boardFile, atomically: true, encoding: .utf8)

        let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
        center.researchRootOverride = researchRoot
        center.researchAgentFactory = { _ in EchoAgentBridge() }
        center.restoreResearchSessions(root: researchRoot, watch: false)

        guard let chat = center.researchSession(forRunID: runID) else {
            return XCTFail("已完成科研课题应能从磁盘无损解码并恢复")
        }
        chat.isDormant = false
        chat.isBusy = false

        let surface = SurfaceState(center: center)
        surface.switchTo(chat)
        let navigation = DesktopNavigation()
        navigation.page = .session
        navigation.rightPanel.openResearchMember(runID: runID, memberID: "coordinator", title: "coordinator")

        let sidebar = DesktopSidebarNSView(
            surface: surface,
            navigation: navigation,
            services: DesktopServices(sideChats: .fixed([])),
            rootView: nil,
            pins: SideChatPins(defaults: defaults),
            archive: SideChatArchive(defaults: defaults),
            openInIsland: { _ in }
        )
        sidebar.frame = NSRect(x: 0, y: 0, width: DesktopSidebar.width - DesktopSidebar.margin * 2, height: 700)
        sidebar.refreshHistory()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        sidebar.layoutSubtreeIfNeeded()

        XCTAssertLessThanOrEqual(sidebar.mainRowFrameForTesting.maxY, sidebar.researchHeaderFrameForTesting.minY)
        let sidebarRow = sidebar.researchRowStatesForTesting["research:\(runID)"]
        XCTAssertEqual(sidebarRow?.stageTag, "GO")
        XCTAssertNotEqual(sidebarRow?.dotState, .running)

        let root = DesktopWindowContentView(surface: surface, navigation: navigation, openInIsland: { _ in })
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        root.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))

        guard let workspace = findView(ResearchWorkspaceNSView.self, in: root),
              let detailView = findView(ResearchMemberDetailNSView.self, in: root) else {
            return XCTFail("应挂载完成态科研工作区与右侧主控详情")
        }

        // 画布、计时器、成员详情均无蓝光 running 态
        XCTAssertEqual(workspace.canvasHubStateForTesting, .done)
        XCTAssertFalse(workspace.canvasIsAnimatingForTesting)
        XCTAssertFalse(workspace.elapsedTimerActiveForTesting)
        XCTAssertEqual(detailView.memberStateForTesting, .done)
        for (_, state) in workspace.canvasWorkerStatesForTesting {
            XCTAssertNotEqual(state, .working)
            XCTAssertNotEqual(state, .background)
        }

        // Stage 03 默认展开、卡头绿色 done，仅含真实子集验证项且指标格式化干净
        XCTAssertEqual(workspace.expandedStagesForTesting, [.stage2])
        XCTAssertEqual(workspace.stageStatesForTesting[.stage2], .done)

        let stage1Rows = workspace.stageRowsForTesting[.stage1] ?? []
        XCTAssertFalse(stage1Rows.contains { $0.state == .working })
        XCTAssertEqual(stage1Rows.first(where: { $0.id == "idea:idea-03" })?.state, .waiting)

        let stage2Rows = workspace.stageRowsForTesting[.stage2] ?? []
        XCTAssertFalse(stage2Rows.contains { $0.state == .working })
        XCTAssertTrue(stage2Rows.contains { $0.id == "trial:idea-01" && $0.state == .done })
        XCTAssertFalse(stage2Rows.contains { $0.id == "trial:idea-02" }, "Stage-1 备选提案不得进入 Stage 03 卡片")
        XCTAssertFalse(stage2Rows.contains { $0.id == "trial:idea-03" }, "Stage-1 候选提案不得进入 Stage 03 卡片")

        let baselineRow = stage2Rows.first { $0.id.hasPrefix("base:") }
        XCTAssertEqual(baselineRow?.state, .done)
        XCTAssertTrue(baselineRow?.trailing.contains("PSNR 17.48") == true)
        XCTAssertFalse(baselineRow?.trailing.contains("534") == true)
        XCTAssertFalse(baselineRow?.trailing.contains("256") == true)

        let valRow = stage2Rows.first { $0.id == "val:report" }
        XCTAssertEqual(valRow?.state, .done)
        XCTAssertEqual(valRow?.trailing, "GO · PASS")
    }

    private func findView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews {
            if let found = findView(type, in: sub) { return found }
        }
        return nil
    }

    private func containsHostingView(in view: NSView) -> Bool {
        let name = String(describing: type(of: view))
        if name.contains("NSHostingView") { return true }
        return view.subviews.contains { containsHostingView(in: $0) }
    }
}
