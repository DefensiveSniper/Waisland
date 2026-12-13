import AppKit

/// 首页上的跳转与动作:打开会话、打开工单、跳到外部智能体所在的 App、派活。
@MainActor
struct HomeRouter {
    let surface: SurfaceState
    let navigation: DesktopNavigation
    let services: DesktopServices

    var center: SessionCenter { surface.center }

    /// 等你收录的投稿:在右侧预览区打开它的正文。
    func openHeld(_ id: String) {
        let panel = navigation.rightPanel
        Task {
            guard let detail = await WikiBridge.heldDetail(id), !detail.path.isEmpty else { return }
            panel.open(.file(Self.heldContentURL(proposalPath: detail.path)))
        }
    }

    /// 投稿正文在哪:收件箱资料(ingest)的投稿只是一张登记单,正文是头里 `extracted`(抽出的文字)
    /// 或 `raw`(原件)指向的文件,路径相对知识库根;其余投稿正文就在投稿本身(文件夹投稿是里面的 proposal.md)。
    static func heldContentURL(proposalPath: String, wikiRoot: String = WikiBridge.root) -> URL {
        let fm = FileManager.default
        var proposal = URL(fileURLWithPath: proposalPath)
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: proposal.path, isDirectory: &isDirectory), isDirectory.boolValue {
            proposal = proposal.appendingPathComponent("proposal.md")
        }
        guard let text = try? String(contentsOf: proposal, encoding: .utf8),
              let fields = MarkdownFrontMatter.split(text)?.fields else { return proposal }
        for key in ["extracted", "raw"] {
            guard let value = fields.first(where: { $0.key == key })?.value, !value.isEmpty else { continue }
            let url = URL(fileURLWithPath: wikiRoot).appendingPathComponent(value)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return proposal
    }

    func openMain() {
        navigation.page = .session
        surface.switchTo(center.mainChat)
    }

    func openTicket(_ id: String) {
        navigation.page = .session
        surface.showTicket(id)
    }

    func openChat(_ id: UUID) {
        guard let chat = center.chatSessions.first(where: { $0.id == id }) else { return }
        navigation.page = .session
        surface.switchTo(chat)
    }

    /// 「等你处理」里点「去回答」:进卡挂着的那条会话,在会话区里答
    func open(_ target: NeedsYou.Target) {
        switch target {
        case .ticket(let id): openTicket(id)
        case .chat(let id): openChat(id)
        }
    }

    /// 画布上点节点:主会话与工单进会话区,外部会话去它所在的 App。
    func open(_ node: DispatchNode) {
        switch node.id {
        case .main:
            openMain()
        case .ticket(let id), .subagent(let id, _):
            openTicket(id)
        case .job:
            navigation.presentSettings(.jobs)
        case .external(let source, let id):
            if let session = services.liveAgents.sessions[.init(source: source, sessionId: id)] {
                openExternal(session)
            }
        }
    }

    func openDone(_ item: DoneItem) {
        switch item.target {
        case .ticket(let id):
            openTicket(id)
        case .chat(let id):
            openChat(id)
        case .evolve:
            navigation.presentSettings(.learned)
        }
    }

    /// 时间线上点一行:去它的会话、在右侧打开回顾,或进「学到的关于我」。
    func open(_ entry: TimelineEntry) {
        switch entry.target {
        case .done(let item): openDone(item)
        case .file(let url): navigation.rightPanel.open(.file(url))
        case .detail(let detail): navigation.rightPanel.open(.detail(detail))
        case nil: break
        }
    }

    // MARK: - 外部会话

    /// 「去处理」:把会话所在的 App 拉到前台。
    func openExternal(_ session: LiveAgentRegistry.Session) {
        if let bundle = Self.bundleID(for: session) { Self.activate(bundleID: bundle) }
    }

    /// 会话所在 App:三家各自的 App 用固定 bundle id,终端与 IDE 用 hook 带来的宿主 bundle id。
    static func bundleID(for session: LiveAgentRegistry.Session) -> String? {
        let own = Bundle.main.bundleIdentifier
        let host = session.bundleId.flatMap { $0.isEmpty || $0 == own ? nil : $0 }
        switch session.entry {
        case .claudeDesktop: return "com.anthropic.claudefordesktop"
        case .codexApp: return "com.openai.codex"
        case .deepseekHarness: return "com.deepseek.dsh"
        case .cli: return host ?? "com.apple.Terminal"
        case .ide, .other: return host
        }
    }

    @discardableResult
    static func activate(bundleID: String) -> Bool {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return app.activate()
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        return true
    }

    // MARK: - 派活

    /// 派活栏:把原文交给主会话。
    @discardableResult
    func dispatch(_ text: String) -> Bool {
        guard let dispatch = SessionCenter.boardDispatch(task: text) else { return false }
        center.sendBoardDispatch(dispatch)
        return true
    }
}
