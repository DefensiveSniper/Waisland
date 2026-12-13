import SwiftUI
import AppKit

// MARK: - 设置 ▸ 学到的关于我 ▸ 知识库
// 知识库(LLM Wiki)记「事」:项目决策、读过的资料、查证过的结论。wai 是唯一写者,
// 其他智能体经收件箱投稿。所有队列语义在 Python(tools/wiki/wk_run.py),这里只调子命令。

struct KnowledgeSettingsSection: View {
    /// WikiEvent 的 `id` 是投稿号(同一投稿会有多条事件),翻页列表需要唯一身份,用 seq。
    private struct RecentEvent: Identifiable {
        let event: WikiEvent
        var id: Int { event.seq }
    }

    /// 冲突提案并排看三份版本、普通提案看全文:都交给宿主页的单一 sheet 出口(同视图叠多个 .sheet 会失效)。
    var onOpenConflict: (String) -> Void
    var onOpenHeld: (String) -> Void
    @AppStorage(SettingsKeys.evolveEnabled) private var evolveEnabled = true
    @State private var status = WikiBridge.Status()
    @State private var held: [WikiBridge.HeldItem] = []
    @State private var recent: [WikiEvent] = []
    @State private var busy = false
    @State private var copied = false

    private static let mcpSnippet =
        "claude mcp add --transport http wai-wiki http://127.0.0.1:\(EventKitHTTPServer.port)/mcp/wiki"

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { status.enabled }, set: { setEnabled($0) })) {
                SettingLabel(
                    title: "启用知识库",
                    caption: evolveEnabled
                        ? "随自进化一起后台维护：收资料、合并投稿、整理页面。"
                        : "需要先打开上方「启用自进化」，知识库随它一起运行。"
                )
            }
            .disabled(busy)

            LabeledContent {
                HStack(spacing: 8) {
                    if !status.drive_path.isEmpty {
                        Button("清除") { setDrive("") }.disabled(busy)
                    }
                    Button(status.drive_path.isEmpty ? "选择文件夹…" : "更换…") { pickDrive() }
                        .disabled(busy || !status.enabled)
                }
            } label: {
                SettingLabel(title: "镜像到 Google Drive", caption: driveCaption)
            }

            if !status.drive_path.isEmpty {
                Toggle(isOn: Binding(get: { status.push_raw }, set: { setPushRaw($0) })) {
                    SettingLabel(title: "同时镜像原始资料",
                                 caption: "把 raw/ 里的原文也推到 Drive，外部智能体可核对原文。体积较大。")
                }
                .disabled(busy || !status.enabled)
            }

            if let counts = status.counts, status.enabled {
                LabeledContent("页面", value: "共 \(counts.pages) 页，另有 \(counts.raw) 份资料")
                LabeledContent("队列", value: "\(counts.pending) 条待处理，\(counts.held) 条等你确认，本周合并了 \(counts.merged_week) 条")
                if counts.lint_issues > 0 {
                    LabeledContent("体检", value: "\(counts.lint_issues) 个问题，已自动提交修复")
                }
                if !status.last_run.isEmpty {
                    LabeledContent("上次维护", value: Self.pretty(status.last_run))
                }
            }

            if status.enabled {
                LabeledContent {
                    Button(copied ? "已复制" : "复制命令") { copySnippet() }
                } label: {
                    SettingLabel(title: "给本机其他智能体用",
                                 caption: "Claude Code 等工具可直连知识库检索与投稿（只暴露知识库，不含岛内其他工具）。")
                }
            }
        } header: {
            Text("知识库 — WAI 记下的事")
        } footer: {
            HStack {
                Text("只有 wai 会写页面，其他来源都是投稿。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if status.enabled {
                    Button("打开知识库目录") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: status.root))
                    }
                }
            }
        }
        .listRowBackground(Color.settingsCard)
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .evolvePipelineDidFinish)) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wikiEventsDidArrive)) { _ in
            Task { await reload() }
        }

        if status.enabled && !held.isEmpty {
            Section {
                ForEach(held) { item in
                    heldRow(item)
                }
            } header: {
                Text("待你确认的投稿")
            } footer: {
                Text("命中安全规则、改动过大、删除页面或两边改动冲突的投稿会停在这里。批准后下一轮维护时合并。")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .listRowBackground(Color.settingsCard)
        }

        if status.enabled && !recent.isEmpty {
            Section {
                PagedList(data: recent.map(RecentEvent.init), perPage: 5, spacing: 8) { item in
                    let e = item.event
                    VStack(alignment: .leading, spacing: 2) {
                        Text(WikiEventText.row(e))
                            .font(.system(size: 12)).lineLimit(2)
                        Text(Self.pretty(e.ts))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 1)
                }
            } header: {
                Text("最近动态")
            } footer: {
                Text("外部投稿的入队、纳入、被拒和待确认也会出现在主会话里。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .listRowBackground(Color.settingsCard)
        }
    }

    @ViewBuilder
    private func heldRow(_ item: WikiBridge.HeldItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                WikiAgentBadge(agent: item.agent)
                Text(Self.opLabel(item.op) + " " + (item.target ?? ""))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if item.conflict == true {
                    Button("对比三份…") { onOpenConflict(item.id) }
                } else {
                    Button("查看") { onOpenHeld(item.id) }
                        .foregroundStyle(.secondary)
                    Button("拒绝") { decide(item.id, approve: false) }
                        .foregroundStyle(.red.opacity(0.85))
                    Button("批准") { decide(item.id, approve: true) }
                }
            }
            .buttonStyle(.plain).font(.system(size: 11))
            if let reason = item.reason, !reason.isEmpty {
                Text(reason).font(.system(size: 10.5)).foregroundStyle(.orange)
            }
            if let preview = item.preview, !preview.isEmpty {
                Text(preview)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .disabled(busy)
    }

    private var driveCaption: String {
        if status.drive_path.isEmpty {
            return "镜像后可以在手机或其他智能体里读，它们通过镜像里的收件箱投稿。"
        }
        if !status.drive_ok { return "\(status.drive_path)（当前不可写，本轮跳过镜像）" }
        let last = status.last_push.isEmpty ? "尚未推送" : "上次推送 \(Self.pretty(status.last_push))"
        return "\(status.drive_path)。\(last)"
    }

    private func reload() async {
        if let s = await WikiBridge.status() { status = s }
        held = status.enabled ? await WikiBridge.held() : []
        recent = status.enabled ? await WikiEventFeed.recent(20) : []
    }

    private func setEnabled(_ on: Bool) {
        mutate { await WikiBridge.setConfig(enabled: on) }
        WikiInboxWatcher.shared.reset()
        if on && evolveEnabled { EvolvePipelineRunner.shared.run(after: 2) }
    }

    /// 换了镜像目录就立刻推一次(不调模型),不用等下一轮维护。
    private func setDrive(_ path: String) {
        mutate {
            let ok = await WikiBridge.setConfig(drivePath: path)
            await MainActor.run { WikiInboxWatcher.shared.reset() }
            if ok && !path.isEmpty { _ = await WikiBridge.run(["push"]) }
            return ok
        }
    }

    private func setPushRaw(_ on: Bool) {
        mutate {
            let ok = await WikiBridge.setConfig(pushRaw: on)
            if ok && on { _ = await WikiBridge.run(["push"]) }
            return ok
        }
    }

    private func pickDrive() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "镜像到这里"
        panel.message = "选择 Google Drive 里的一个文件夹（建议新建 wai-wiki）"
        let drive = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage")
        if FileManager.default.fileExists(atPath: drive.path) { panel.directoryURL = drive }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setDrive(url.path)
    }

    private func decide(_ id: String, approve: Bool) {
        mutate {
            let ok = await WikiBridge.run([approve ? "approve" : "reject", id]) != nil
            await MainActor.run { WikiEventFeed.shared.poll() }   // 裁决本身也是事件,卡片跟着变
            return ok
        }
        if approve { WikiTickScheduler.shared.kick(after: 5) }   // 批准的投稿马上合并,不等下一轮
    }

    private func mutate(_ op: @escaping () async -> Bool) {
        busy = true
        Task {
            _ = await op()
            await reload()
            busy = false
        }
    }

    private func copySnippet() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.mcpSnippet, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }

    static func opLabel(_ op: String?) -> String {
        switch op {
        case "append": return "补充"
        case "revise": return "修改"
        case "new": return "新建"
        case "delete": return "删除"
        case "ingest": return "收录"
        default: return op ?? ""
        }
    }

    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static func pretty(_ iso: String) -> String {
        guard let d = isoParser.date(from: iso) else { return iso }
        return displayFormatter.string(from: d)
    }
}

/// 投稿方角标:待确认卡片与全文弹窗共用。
private struct WikiAgentBadge: View {
    let agent: String?

    var body: some View {
        Text(agent ?? "未知")
            .font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Capsule().fill(.white.opacity(0.08)))
            .foregroundStyle(.secondary)
    }
}

/// 待确认投稿的全文。卡片里只有前 4 行预览,看完回到卡片上批准或拒绝。
struct WikiHeldSheet: View {
    let id: String
    var onClose: () -> Void
    @State private var detail: WikiBridge.HeldDetail?
    @State private var missing = false

    /// `detail` 给离屏快照用:直接带上内容,不起子进程。
    init(id: String, detail: WikiBridge.HeldDetail? = nil, onClose: @escaping () -> Void) {
        self.id = id
        self.onClose = onClose
        _detail = State(initialValue: detail)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(detail.map { KnowledgeSettingsSection.opLabel($0.op) + " " + ($0.target ?? "") } ?? id)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                if let d = detail { WikiAgentBadge(agent: d.agent) }
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            if let reason = detail?.reason, !reason.isEmpty {
                Text(reason).font(.system(size: 11.5)).foregroundStyle(.orange)
            }
            if let d = detail {
                ScrollView {
                    Text(d.body.isEmpty ? "(空)" : d.body)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 240)
                HStack(spacing: 8) {
                    Text(d.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: d.path)])
                    }
                    .buttonStyle(.plain).font(.system(size: 11))
                    .foregroundStyle(.blue.opacity(0.9))
                }
            } else if missing {
                Text("读不到这条投稿，可能已经处理过了。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SkeletonParagraph(lines: 8, title: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(18)
        .frame(width: 620, height: 540)
        .task {
            guard detail == nil else { return }
            detail = await WikiBridge.heldDetail(id)
            missing = detail == nil
        }
    }
}

/// 冲突提案:base / 本地现状 / 镜像端改动三份并排,用户挑一份作为最终内容。
struct WikiConflictSheet: View {
    let id: String
    var onClose: () -> Void
    @State private var versions: WikiBridge.Versions?
    @State private var busy = false
    /// 读取或采用失败时的一句提示,nil 表示没有失败。
    @State private var failure: String?

    /// resolve 子命令失败时照样正常退出,成败看这个字段。
    private struct ResolveReply: Decodable { var ok = false }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("两边改动冲突").font(.headline)
                    Text(versions?.target ?? id).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("稍后再说") { onClose() }
            }
            if let v = versions {
                if let failure {
                    Text(failure).font(.system(size: 11.5)).foregroundStyle(.orange)
                }
                HStack(alignment: .top, spacing: 10) {
                    column("上次推送的版本", v.base, pick: "base")
                    column("本地现状", v.current, pick: "current")
                    column("Drive 里的改动", v.external, pick: "external")
                }
            } else if let failure {
                VStack(spacing: 10) {
                    Text(failure).foregroundStyle(.secondary)
                    Button("重试") { Task { await load() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SkeletonParagraph(lines: 8, title: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(18)
        .frame(width: 1_020, height: 620)
        .task { await load() }
    }

    /// 子进程失败或查不到目标页面都算读取失败,不停在转圈上。
    private func load() async {
        failure = nil
        let loaded = await WikiBridge.versions(id)
        versions = loaded?.target.isEmpty == false ? loaded : nil
        if versions == nil { failure = "读不到这条冲突的三份版本，可能已经处理过了。" }
    }

    private func column(_ title: String, _ text: String, pick: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("用这一版") { resolve(pick) }.disabled(busy || text.isEmpty)
            }
            ScrollView {
                Text(text.isEmpty ? "(空)" : text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
        }
        .frame(maxWidth: .infinity)
    }

    private func resolve(_ pick: String) {
        busy = true
        failure = nil
        Task {
            let ok = await WikiBridge.decode(ResolveReply.self, ["resolve", id, "--pick", pick])?.ok == true
            busy = false
            guard ok else {
                failure = "这一版没能写进知识库，可以再试一次。"
                return
            }
            WikiEventFeed.shared.poll()   // 裁决也是事件:主会话卡片与待确认列表随新事件刷新
            onClose()
        }
    }
}
