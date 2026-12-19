import SwiftUI

/// 放大画布右侧的节点详情:状态、工作目录、模型、派出时间、任务原文与最近几步;
/// 工单可插话、问进度、打开、停止,外部会话可跳到所在 App。
struct NodeInspector: View {
    let node: DispatchNode
    let now: Date
    let feed: HomeFeed
    let router: HomeRouter
    let onClose: () -> Void

    @State private var interjecting = false
    @State private var draft = ""
    @State private var note: String?
    @FocusState private var draftFocused: Bool

    private var center: SessionCenter { feed.center }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            head
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    facts
                    content
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            footer
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(HomeInk.panel)
        .overlay(alignment: .leading) { Rectangle().fill(DeskInk.hairline).frame(width: 1) }
        .onChange(of: node.id) { _, _ in
            interjecting = false
            draft = ""
            note = nil
        }
    }

    // MARK: - 头

    private var head: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Text(node.kind == .subagent ? "子智能体 · \(node.title)" : node.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeskInk.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    StatusPulseDot(color: statusColor, size: 7, breathing: node.status == .running)
                    Text(statusLine)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Text(badge)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.72))
                .padding(.horizontal, 7)
                .padding(.vertical, 1)
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.16)))
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.7))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(EdgeInsets(top: 16, leading: 18, bottom: 10, trailing: 14))
    }

    private var badge: String {
        switch node.kind {
        case .main: return "主会话"
        case .job: return "定时任务"
        case .ticket: return "工单"
        case .subagent: return "内核子智能体"
        case .external: return node.agent.map(DispatchGraph.agentName) ?? "终端"
        }
    }

    private var statusColor: Color {
        switch node.status {
        case .running: return node.kind == .external ? WaiInk.done : WaiInk.running
        case .waiting: return WaiInk.waiting
        default: return WaiInk.mute
        }
    }

    private var elapsed: String {
        node.startedAt.map { HomeClock.duration(now.timeIntervalSince($0)) } ?? "--:--"
    }

    private var statusLine: String {
        switch node.status {
        case .running:
            if node.kind == .ticket { return "在跑 · 第 \(node.stepCount) 步 · \(elapsed)" }
            return node.startedAt == nil ? "在跑" : "在跑 · \(elapsed)"
        case .waiting: return "等你处理" + (node.waitingFor.map { " · \($0)" } ?? "")
        case .idle: return node.kind == .ticket ? "等后续" : "空闲"
        case .scheduled:
            guard let due = node.dueAt else { return "定时" }
            let left = due.timeIntervalSince(now)
            return left <= 0 ? "到点,等主会话空下来就跑" : "\(HomeClock.time(due)) 到点 · 还有 \(HomeClock.duration(left))"
        }
    }

    // MARK: - 字段

    private var facts: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0)
                        .foregroundStyle(Color.white.opacity(0.56))
                        .frame(width: 56, alignment: .leading)
                    Text(row.1)
                        .font(row.2 ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                        .foregroundStyle(DeskInk.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 12))
        .padding(EdgeInsets(top: 4, leading: 18, bottom: 12, trailing: 18))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1) }
    }

    /// (标签, 值, 等宽)
    private var rows: [(String, String, Bool)] {
        var out: [(String, String, Bool)] = []
        switch node.id {
        case .ticket(let ticket), .subagent(let ticket, _):
            guard let r = center.botCluster.ticket(ticket) else { return out }
            let chat = center.botCluster.chat(ticket)
            out.append(("工作目录", Self.shortPath(r.directory), true))
            let model = r.model ?? chat?.posture.model ?? center.mainChat.posture.model
            let effort = r.effort ?? chat?.posture.effort
            out.append(("模型", effort.map { "\(model) · \($0)" } ?? model, false))
            out.append(("权限", PermissionMode(rawValue: r.permission)?.label ?? r.permission, false))
            out.append(("开单", HomeClock.time(r.createdAt), false))
            if case .ticket = node.id {
                let subs = (chat?.subagents ?? []).filter(\.state.isActive)
                if !subs.isEmpty {
                    out.append(("子智能体", "\(subs.count) 个 · " + subs.map(\.name).joined(separator: "、"), false))
                }
            } else {
                out.append(("属于", "工单「\(r.title)」", false))
            }
        case .external(let source, let id):
            let session = feed.services.liveAgents.sessions[.init(source: source, sessionId: id)]
            out.append(("位置", node.place ?? "", false))
            if let cwd = node.cwd { out.append(("工作目录", Self.shortPath(cwd), true)) }
            if let started = node.startedAt { out.append(("开始", HomeClock.time(started), false)) }
            if let count = session?.subagentCount, count > 0 { out.append(("子智能体", "\(count) 个在跑", false)) }
            out.append(("会话", id, true))
        case .main:
            out.append(("模型", center.mainChat.posture.model, false))
            out.append(("权限", center.mainChat.permissionMode.label, false))
            out.append(("工单", "\(node.dispatched) 张未结束", false))
        case .job(let id):
            if let job = feed.board.jobs.first(where: { $0.id == id }) {
                out.append(("频率", job.scheduleLabel, false))
                if let last = job.lastRunAt { out.append(("上次", HomeClock.time(last), false)) }
            }
        }
        return out
    }

    @ViewBuilder private var content: some View {
        switch node.id {
        case .ticket(let ticket):
            if let r = center.botCluster.ticket(ticket) {
                section("任务") {
                    Text(r.task)
                        .font(.system(size: 12.5))
                        .lineSpacing(4)
                        .foregroundStyle(Color.white.opacity(0.82))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                section("最近几步") { steps(ticket: ticket, record: r) }
            }
        case .subagent(let ticket, let thread):
            if let sub = center.botCluster.chat(ticket)?.subagent(thread) {
                if let prompt = sub.prompt {
                    section("任务") {
                        Text(prompt).font(.system(size: 12.5)).foregroundStyle(Color.white.opacity(0.82))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                section("最近几步") {
                    stepList(sub.steps.filter { !$0.isThinking }.suffix(4).map { ($0.title, $0.detail, $0.state) })
                }
            }
        case .external:
            if let step = node.status == .waiting ? node.waitingFor : node.step {
                section(node.status == .waiting ? "在等你确认" : "最近一步") {
                    Text(step)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(node.status == .waiting ? WaiInk.waiting : Color.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        default:
            EmptyView()
        }
    }

    private func steps(ticket: String, record: Ticket) -> some View {
        let live: [(String, String?, AgentStep.State)]
        if node.isActive, let chat = center.botCluster.chat(ticket) {
            live = SessionCenter.botTurnSteps(chat, from: center.botCluster.turnFirstMessage[ticket] ?? 0)
                .filter { !$0.isThinking }.suffix(5).map { ($0.title, $0.detail, $0.state) }
        } else {
            live = (record.lastTools ?? []).suffix(5).map { ($0.name, $0.summary, $0.isError ? .failed : .done) }
        }
        return stepList(live)
    }

    @ViewBuilder private func stepList(_ items: [(String, String?, AgentStep.State)]) -> some View {
        if items.isEmpty {
            Text("还没有调用工具").font(.system(size: 12)).foregroundStyle(DeskInk.secondary)
        } else {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        StatusPulseDot(color: item.2 == .running ? WaiInk.running
                                       : item.2 == .failed ? HomeInk.danger : WaiInk.done,
                                       size: 7, breathing: item.2 == .running)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SubagentRecord.stripEllipsis(item.0))
                                .font(.system(size: 12.5, weight: item.2 == .running ? .semibold : .regular))
                                .foregroundStyle(DeskInk.primary)
                            if let detail = item.1, !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.6))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.6))
            body()
        }
        .padding(EdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1) }
    }

    // MARK: - 动作

    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note {
                Text(note).font(.system(size: 11.5)).foregroundStyle(HomeInk.runningText)
            }
            if interjecting, case .ticket(let ticket) = node.id {
                HStack(spacing: 6) {
                    TextField("对它说一句…", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .focused($draftFocused)
                        .onSubmit { sendInterjection(ticket) }
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    InspectorButton(title: "发送", style: .primary) { sendInterjection(ticket) }
                        .frame(width: 56)
                }
            }
            actions
        }
        .padding(EdgeInsets(top: 12, leading: 18, bottom: 16, trailing: 18))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1) }
    }

    @ViewBuilder private var actions: some View {
        let grid = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        switch node.id {
        case .ticket(let ticket):
            LazyVGrid(columns: grid, spacing: 8) {
                InspectorButton(title: "插话") {
                    interjecting.toggle()
                    draftFocused = interjecting
                }
                InspectorButton(title: "问进度", enabled: node.status == .running) { askProgress(ticket) }
                InspectorButton(title: "打开", style: .primary) { router.openTicket(ticket) }
                InspectorButton(title: "停止", style: .danger, enabled: node.isActive) {
                    if center.abortTicketTurn(ticket) { note = "已停止这一轮" }
                }
            }
        case .subagent(let ticket, _):
            InspectorButton(title: "打开它所在的工单", style: .primary) { router.openTicket(ticket) }
        case .external(let source, let id):
            if let session = feed.services.liveAgents.sessions[.init(source: source, sessionId: id)] {
                if HomeRouter.bundleID(for: session) != nil {
                    InspectorButton(title: "跳到 \(node.place ?? "所在 App")", style: .primary) { router.openExternal(session) }
                }
            }
        case .main:
            InspectorButton(title: "打开主会话", style: .primary) { router.openMain() }
        case .job:
            InspectorButton(title: "在设置里查看", style: .primary) { router.open(node) }
        }
    }

    private func sendInterjection(_ ticket: String) {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        interjecting = false
        note = ""
        Task {
            await center.interjectTicket(ticket, text: text) {
                draft = draft.isEmpty ? text : text + "\n" + draft
                interjecting = true
                note = "插话未送达"
            }
        }
    }

    private func askProgress(_ ticket: String) {
        note = "已问进度,回答会出现在主会话里"
        Task {
            do {
                _ = try await center.sendToTicket(ticket, message: "", mode: "progress")
            } catch {
                note = "这一轮已经结束"
            }
        }
    }

    static func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// 详情栏底部的按钮。
struct InspectorButton: View {
    enum Style { case plain, primary, danger }

    let title: String
    var style: Style = .plain
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: style == .primary ? .semibold : .regular))
                .foregroundStyle(foreground)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .contentShape(Rectangle())
        }
        // 停用只压这一层 0.4,不再叠系统那层变暗
        .buttonStyle(PhaseButtonStyle(ownsDisabled: true) { label, phase in
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            label
                .background(shape.fill(background(phase))
                    .overlay(shape.fill(style == .primary ? ButtonInk.solidOverlay(phase) : .clear)))
                .opacity(phase.enabled ? 1 : 0.4)
        })
        .disabled(!enabled)
    }

    private var foreground: Color {
        switch style {
        case .plain: return DeskInk.primary
        case .primary: return DeskInk.onAccent
        case .danger: return HomeInk.dangerText
        }
    }

    private func background(_ phase: ButtonPhase) -> Color {
        switch style {
        case .plain: return Color.white.opacity(ButtonInk.fill(rest: 0.1, hover: 0.16, phase))
        case .primary: return WaiInk.running
        case .danger: return HomeInk.danger.opacity(ButtonInk.fill(rest: 0.16, hover: 0.22, phase))
        }
    }
}
