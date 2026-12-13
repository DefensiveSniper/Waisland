import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 科研工作区三态离屏图（Overview / Board / Members），全部数据落临时目录。
    @MainActor
    static func snapshotResearch(dir: URL) {
        let names = ["research-overview", "research-board", "research-members"]
        guard names.contains(where: wanted) else { return }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-research-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let researchRoot = scratch.appendingPathComponent("research", isDirectory: true)
        let ticketsDir = scratch.appendingPathComponent("tickets", isDirectory: true)
        let now = Date()

        let primaryRunID = "20261209-ts-rag-a3f1"
        let secondaryRunID = "20261209-ood-vit-7c20"
        let paperDocURL = writePrimaryResearchFixture(runID: primaryRunID, root: researchRoot, now: now)
        writeSecondaryResearchFixture(runID: secondaryRunID, root: researchRoot, now: now)

        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: DesktopRightDock.widthKey)
        defaults.set(392.0, forKey: DesktopRightDock.widthKey)
        defer {
            if let savedWidth { defaults.set(savedWidth, forKey: DesktopRightDock.widthKey) }
            else { defaults.removeObject(forKey: DesktopRightDock.widthKey) }
        }

        let captures: [(String, ResearchWorkspaceTab)] = [
            ("research-overview", .overview),
            ("research-board", .board),
            ("research-members", .members),
        ]

        for (name, tab) in captures where wanted(name) {
            let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
            center.researchRootOverride = researchRoot

            let primaryStore = center.researchStore(for: primaryRunID, root: researchRoot, watch: false)
            let primaryChat = ChatSession(
                role: .research,
                agent: EchoAgentBridge(),
                permissionMode: .auto,
                researchRunID: primaryRunID,
                researchStore: primaryStore
            )
            primaryChat.customTitle = "零样本时序检索增强预测"
            primaryChat.isBusy = true
            primaryChat.lastActivityAt = now
            center.registerResearchSession(primaryChat, store: primaryStore)

            let secondaryStore = center.researchStore(for: secondaryRunID, root: researchRoot, watch: false)
            let secondaryChat = ChatSession(
                role: .research,
                agent: EchoAgentBridge(),
                permissionMode: .auto,
                researchRunID: secondaryRunID,
                researchStore: secondaryStore
            )
            secondaryChat.customTitle = "视觉 Transformer OOD"
            secondaryChat.isDormant = true
            secondaryChat.lastActivityAt = now.addingTimeInterval(-900)
            center.registerResearchSession(secondaryChat, store: secondaryStore)

            let closedSides = SideChatHistory.fixed([
                .init(id: "res-side-1", title: "WAI 主题适配", lastActivityAt: now.addingTimeInterval(-7_200)),
                .init(id: "res-side-2", title: "整理 MCP 工具注解", lastActivityAt: now.addingTimeInterval(-86_400)),
            ])

            let surface = SurfaceState(center: center)
            surface.switchTo(primaryChat)

            let navigation = DesktopNavigation()
            navigation.page = .session
            navigation.rightPanel.openResearchFile(runID: primaryRunID, url: paperDocURL, pinned: true)
            navigation.rightPanel.openResearchMember(runID: primaryRunID, memberID: "paper-reader-1", title: "paper-reader-1")

            let root = DesktopRootView(surface: surface, navigation: navigation) { _ in }
                .environmentObject(DesktopServices(sideChats: closedSides))

            let hosting = NSHostingController(rootView: root)
            hosting.sizingOptions = []
            let window = MainWindow.make(contentViewController: hosting)
            window.setContentSize(NSSize(width: 1380, height: 900))
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            hideFromScreen(window)
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }

            RunLoop.current.run(until: Date().addingTimeInterval(0.7))
            window.repositionTrafficLights()

            if tab != .overview, let content = window.contentView,
               let workspace = findResearchWorkspace(in: content) {
                workspace.selectTab(tab)
                RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            }

            guard let frameView = window.contentView?.superview else { continue }
            frameView.layoutSubtreeIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { continue }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
            }
        }
    }

    @MainActor
    private static func findResearchWorkspace(in view: NSView) -> ResearchWorkspaceNSView? {
        if let ws = view as? ResearchWorkspaceNSView { return ws }
        for sub in view.subviews {
            if let found = findResearchWorkspace(in: sub) { return found }
        }
        return nil
    }

    private static func writePrimaryResearchFixture(runID: String, root: URL, now: Date) -> URL {
        let paths = ResearchRunPaths(runID: runID, root: root)
        let fm = FileManager.default
        for dir in [paths.runDirectory, paths.inboxDirectory, paths.rawLiteratureDirectory,
                    paths.ideasDirectory, paths.trialsDirectory,
                    paths.runDirectory.appendingPathComponent("wiki/sources", isDirectory: true)] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let paperURL = paths.runDirectory.appendingPathComponent("wiki/sources/paper-ts-rag-2025.md")
        let paperDoc = """
        ---
        title: "TS-RAG: Retrieval-Augmented Generation for Zero-Shot Time Series"
        paper_id: arxiv:2503.09142
        venue: NeurIPS 2025
        year: 2025
        code_url: https://github.com/ts-rag/ts-rag
        datasets: [ETTh1, ETTh2, ETTm1, ETTm2, Weather, Electricity, Exchange]
        limitation_tags: [boundary_jump, freq_entanglement, noisy_retrieval]
        reading_schema_version: 1
        ---

        ## Core Problem & Thesis
        在不重训冻结时序基础模型的前提下，引入外部历史轨迹检索增强，提升跨领域零样本长期预测精度。

        ## Methodological Limitations
        - **Methodological Flaw**：检索片段作为整体块直接融合，无边界锚定与频域分解。
        - **Why it limits the method**：预测起点出现阶跃跳变，高频噪声污染稳态趋势。
        - **Opportunity for Improvement**：终点锚定 + rFFT 三频带门控 + 低置信零回退安全阀。
        """
        try? paperDoc.write(to: paperURL, atomically: true, encoding: .utf8)

        let started = ResearchTimestamp.format(now.addingTimeInterval(-41 * 60))
        let updated = ResearchTimestamp.format(now)
        let board = ResearchBoardSnapshot(
            schemaVersion: 1,
            runID: runID,
            direction: "零样本时序检索增强预测",
            status: .running,
            currentStage: .stage0Literature,
            startedAt: started,
            updatedAt: updated,
            stages: [
                ResearchStageID.stage0.rawValue: ResearchStageSummary(
                    state: .running,
                    summary: "4/6 篇已入 Wiki · 科研通 2 篇后台等待",
                    startedAt: started,
                    updatedAt: updated
                ),
                ResearchStageID.stage1.rawValue: ResearchStageSummary(
                    state: .pending,
                    summary: "待 Stage 0 锁定开源基线后启动"
                ),
                ResearchStageID.stage2.rawValue: ResearchStageSummary(
                    state: .pending,
                    summary: "待 Stage 1 查新排榜完成后启动"
                ),
            ],
            activeWorkers: [
                ResearchWorker(
                    id: "paper-reader-1",
                    role: "Map · 单篇精读",
                    stage: ResearchStageID.stage0.rawValue,
                    target: "精读 TS-RAG (2025) → wiki/sources/",
                    state: .working,
                    detail: "已抽取 YAML Frontmatter + 3 条三段式局限，正在调用 wiki_submit 写入双层精读卡。",
                    docRef: "wiki/sources/paper-ts-rag-2025.md",
                    startedAt: ResearchTimestamp.format(now.addingTimeInterval(-134)),
                    updatedAt: updated
                ),
                ResearchWorker(
                    id: "paper-reader-2",
                    role: "Map · 单篇精读",
                    stage: ResearchStageID.stage0.rawValue,
                    target: "精读 Post-hoc Revision，核对开源依赖",
                    state: .working,
                    detail: "extract formulations · 校验 GitHub 依赖与子集评测脚本",
                    docRef: "wiki/sources/paper-ts-rag-2025.md",
                    startedAt: ResearchTimestamp.format(now.addingTimeInterval(-108)),
                    updatedAt: updated
                ),
                ResearchWorker(
                    id: "synthesizer",
                    role: "Reduce · 综合",
                    stage: ResearchStageID.stage0.rawValue,
                    target: "等待本批精读卡汇合后构建矩阵",
                    state: .waiting,
                    detail: "待消费 00_literature/papers_matrix.json",
                    docRef: nil,
                    startedAt: started,
                    updatedAt: updated
                ),
                ResearchWorker(
                    id: "ablesci-watch",
                    role: "后台进程",
                    stage: ResearchStageID.stage0.rawValue,
                    target: "每 3m 检查 AS-88412 / AS-88419（零 token）",
                    state: .background,
                    detail: "后台轮询 · AS-88412 / AS-88419",
                    docRef: nil,
                    startedAt: started,
                    updatedAt: updated
                ),
            ],
            literatureStats: ResearchLiteratureStats(
                discovered: 68, shortlisted: 20, wikiHit: 1, oaDone: 2,
                ablesciPending: 2, userUpload: 1, cardsReady: 4
            ),
            literatureItems: [
                ResearchLiteratureItem(
                    paperID: "arxiv:2503.09142",
                    title: "TS-RAG: Retrieval-Augmented Generation for Zero-Shot Time Series",
                    year: 2025, venue: "NeurIPS", channel: .l1, state: "indexed_wiki",
                    wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
                ResearchLiteratureItem(
                    paperID: "arxiv:2501.04421",
                    title: "Chronos-Bolt: Fast Pretrained Time Series Models",
                    year: 2025, venue: "arXiv", channel: .l0, state: "indexed_wiki",
                    wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
                ResearchLiteratureItem(
                    paperID: "arxiv:2504.11803",
                    title: "Instance-Aware Post-hoc Revision in Long-Horizon Forecasting",
                    year: 2025, venue: "NeurIPS", channel: .l1, state: "indexed_wiki",
                    wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
                ResearchLiteratureItem(
                    paperID: "doi:10.1145/freq-decoupled-2026",
                    title: "Frequency-Decoupled Retrieval for Non-Stationary Series",
                    year: 2026, venue: "ICML", channel: .l2, state: "waiting_ablesci",
                    assistID: "AS-88412", wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
                ResearchLiteratureItem(
                    paperID: "doi:10.1109/tpami.spectral-2026",
                    title: "Adaptive Spectral Gating for Industrial Sensor Forecasting",
                    year: 2026, venue: "IEEE TPAMI", channel: .l2, state: "waiting_ablesci",
                    assistID: "AS-88419", wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
                ResearchLiteratureItem(
                    paperID: "local:ett-split-notes",
                    title: "ETT & Weather Zero-Shot Split Notes",
                    year: 2025, venue: "本地自传", channel: .l3, state: "indexed_wiki",
                    wikiPath: "wiki/sources/paper-ts-rag-2025.md"
                ),
            ]
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(board) {
            try? data.write(to: paths.boardFile, options: .atomic)
        }

        let events: [ResearchEvent] = [
            ResearchEvent(
                ts: ResearchTimestamp.format(now.addingTimeInterval(-41 * 60)),
                seq: 1,
                stage: ResearchStageID.stage0.rawValue,
                actor: "coordinator",
                kind: "run_initialized",
                title: "初始化课题工作区",
                detail: "已创建目录 `~/.wai/research/\(runID)/`，派发 @paper-reader-1 与 @paper-reader-2 并发精读。"
            ),
            ResearchEvent(
                ts: ResearchTimestamp.format(now.addingTimeInterval(-35 * 60)),
                seq: 2,
                stage: ResearchStageID.stage0.rawValue,
                actor: "ablesci-watch",
                kind: "ablesci_published",
                title: "后台监听科研通应助",
                detail: "已挂后台监听 `AS-88412` / `AS-88419`（零 token），到件校验通过后自动通过 `<exec_report>` 唤醒会话。"
            ),
            ResearchEvent(
                ts: ResearchTimestamp.format(now.addingTimeInterval(-12 * 60)),
                seq: 3,
                stage: ResearchStageID.stage0.rawValue,
                actor: "paper-reader-1",
                kind: "wiki_indexed",
                title: "完成单篇双层精读入 Wiki",
                detail: "@coordinator 已读取 `raw/ts-rag-2025.extracted.md` 并沉淀双层精读卡；`TS-RAG` 开源代码完整、单卡 4 分钟可跑子集，推荐锁定为基线。",
                verdict: "accept",
                artifacts: ["wiki/sources/paper-ts-rag-2025.md"]
            ),
        ]
        let lineEncoder = JSONEncoder()
        lineEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = events.compactMap { ev -> String? in
            guard let data = try? lineEncoder.encode(ev) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n") + "\n"
        try? lines.write(to: paths.eventsFile, atomically: true, encoding: .utf8)
        return paperURL
    }

    private static func writeSecondaryResearchFixture(runID: String, root: URL, now: Date) {
        let paths = ResearchRunPaths(runID: runID, root: root)
        try? FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)
        let started = ResearchTimestamp.format(now.addingTimeInterval(-16 * 60))
        let board = ResearchBoardSnapshot.initial(runID: runID, direction: "视觉 Transformer 分布外检测", now: now.addingTimeInterval(-16 * 60))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(board) {
            try? data.write(to: paths.boardFile, options: .atomic)
        }
        let initLine = "{\"actor\":\"coordinator\",\"artifacts\":[],\"detail\":\"已开启独立科研会话\",\"kind\":\"run_initialized\",\"seq\":1,\"stage\":\"stage_0\",\"title\":\"初始化课题\",\"ts\":\"\(started)\",\"verdict\":\"\"}\n"
        try? initLine.write(to: paths.eventsFile, atomically: true, encoding: .utf8)
    }
}
