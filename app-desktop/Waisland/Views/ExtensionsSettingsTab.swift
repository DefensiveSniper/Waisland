import SwiftUI
import AppKit

// MARK: - 设置 ▸ 扩展
// 从 SettingsView.swift 拆出(AGENT.md 规则:单文件 < 1000 行)。
// 一页两块:上面 MCP 服务器(连接状态与工具),下面技能(按来源筛选,逐条启停、查看、删除)。
// 技能三类来源判据是 SKILL.md 的 `metadata.origin`:导入(无该键)/ 会话蒸馏 / 演示录制。

struct ExtensionsSettingsTab: View {
    let vm: SurfaceState

    var body: some View {
        Form {
            ExtMcpSection(vm: vm)
            ExtSkillsSection()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }
}

// MARK: - MCP 服务器

/// 已配置的 MCP 服务器及其连接、认证状态。数据来自 app-server 的 mcpServerStatus/list。
private struct ExtMcpSection: View {
    let vm: SurfaceState
    @State private var servers: [[String: Any]] = []
    @State private var loading = false
    @State private var errorMsg: String?

    var body: some View {
        Section {
            if loading && servers.isEmpty {
                SkeletonRows(count: 3, leading: .icon, rowHeight: 40, horizontalPadding: 0)
            } else if let errorMsg {
                Label(errorMsg, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if servers.isEmpty {
                Text("还没有配置 MCP 服务器。在 wai 的 config.toml 里的 [mcp_servers] 段添加。")
                    .foregroundStyle(.secondary)
            }
            ForEach(servers.indices, id: \.self) { i in
                // 身份钉在服务器名上:刷新后返回顺序变化时,展开态跟着名字走
                McpServerRow(server: servers[i])
                    .id((servers[i]["name"] as? String) ?? "#\(i)")
            }
        } header: {
            HStack {
                Text("MCP 服务器")
                Spacer()
                HoverIconButton(symbol: "arrow.clockwise", help: "刷新", spinning: loading) {
                    Task { await load() }
                }
            }
        }
        .listRowBackground(Color.settingsCard)
        .task { await load() }
    }

    private func load() async {
        loading = true
        errorMsg = nil
        do {
            servers = try await vm.agent.listExtensionsMcpServers()
        } catch {
            servers = []
            errorMsg = "查询失败：\(error.localizedDescription)"
        }
        loading = false
    }
}

/// 一台 MCP 服务器:状态点、名称、一句状态;连上的可以展开看工具。
private struct McpServerRow: View {
    let server: [String: Any]
    @State private var expanded = false

    private var name: String { (server["name"] as? String) ?? "?" }
    private var toolCount: Int { (server["toolCount"] as? Int) ?? 0 }
    private var authStatus: String { (server["authStatus"] as? String) ?? "unsupported" }
    private var serverInfoName: String? {
        (server["serverInfo"] as? [String: Any])?["name"] as? String
    }
    private var toolNames: [String] {
        ((server["tools"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
    }
    /// 工具数 > 0 → 已连接;否则 → 未就绪/无工具
    private var isConnected: Bool { toolCount > 0 }

    private var summary: String {
        var parts = [isConnected ? "已连接，\(toolCount) 个工具" : "未就绪"]
        if let info = serverInfoName, info != name { parts.append(info) }
        if authStatus != "unsupported" { parts.append(authPhrase(authStatus)) }
        return parts.joined(separator: "，")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(isConnected ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if isConnected && !toolNames.isEmpty {
                    Button(expanded ? "收起" : "查看工具") {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    }
                    .controlSize(.small)
                }
            }
            if expanded && !toolNames.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)],
                          alignment: .leading, spacing: 6) {
                    ForEach(toolNames, id: \.self) { tool in
                        Text(tool)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.leading, 18)
            }
        }
        .padding(.vertical, 2)
    }

    private func authPhrase(_ status: String) -> String {
        switch status.lowercased() {
        case "nologgedin":  return "还没登录"
        case "bearertoken": return "用 Bearer Token 认证"
        case "oauth":       return "用 OAuth 认证"
        default:            return "认证状态为 \(status)"
        }
    }
}

// MARK: - 技能

/// `~/.wai/evolve/skills/` 下的技能,按来源筛选。加载与否一律等价于「在根目录」——loader 只扫那儿,草稿也被加载。
private struct ExtSkillsSection: View {
    enum Filter: Hashable { case all, imported, evolved, playbook }

    @State private var filter: Filter = .all
    @State private var imported: [LearnedSkill] = []
    @State private var evolved: [LearnedSkill] = []
    @State private var playbooks: [LearnedSkill] = []
    @State private var loaded = false
    @State private var refreshGeneration = 0
    @State private var viewing: LearnedSkill?
    @State private var pendingDelete: LearnedSkill?

    private var shown: [LearnedSkill] {
        switch filter {
        case .all:      return imported + evolved + playbooks
        case .imported: return imported
        case .evolved:  return evolved
        case .playbook: return playbooks
        }
    }

    private var filterOptions: [(value: Filter, title: String)] {
        [(.all, "全部 \(imported.count + evolved.count + playbooks.count)"),
         (.imported, "导入的 \(imported.count)"),
         (.evolved, "会话蒸馏 \(evolved.count)"),
         (.playbook, "演示录制 \(playbooks.count)")]
    }

    private var emptyHint: String {
        switch filter {
        case .all, .imported: return "还没有技能。把带 SKILL.md 的文件夹放进技能目录，WAI 就会加载。"
        case .evolved:  return "还没有从会话蒸馏出的技能。"
        case .playbook: return "还没有录制的 Playbook。在岛上用 /teach 演示一次即可生成。"
        }
    }

    var body: some View {
        Section {
            if !loaded {
                SkeletonRows(count: 3, rowHeight: 40, horizontalPadding: 0)
            } else if shown.isEmpty {
                Text(emptyHint).foregroundStyle(.secondary)
            } else {
                PagedList(data: shown, perPage: 8, spacing: 12) { skill in
                    SkillRow(skill: skill,
                             showOrigin: filter == .all,
                             onView: { viewing = skill },
                             onToggle: { toggle(skill) },
                             onReveal: { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: skill.path)]) },
                             onDelete: { pendingDelete = skill })
                }
                .padding(.vertical, 2)
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text("技能")
                Spacer()
                DropdownPicker(selection: $filter, options: filterOptions)
                    .font(.system(size: 12, weight: .regular))
                    .fixedSize()
            }
        } footer: {
            HStack {
                Spacer()
                Button("打开技能目录") { NSWorkspace.shared.open(SkillStore.root) }
            }
            .padding(.top, 4)
        }
        .listRowBackground(Color.settingsCard)
        .onAppear(perform: refresh)
        .confirmationDialog("删除「\(pendingDelete.map(Self.name) ?? "")」？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } })) {
            Button("删除", role: .destructive) {
                if let skill = pendingDelete { SkillStore.delete(skill) }   // 根目录与停用区一起清
                pendingDelete = nil
                refresh()
            }
        } message: {
            Text("技能文件夹会从磁盘上删掉，无法恢复。只想暂时不用的话，关掉右边的开关就行。")
        }
        // 关闭不刷新:查看不改任何状态,而每次 dismiss 重建列表会让 sheet 绑定的 identity
        // 在动画未结束时抖动,重复开关几次后按钮就点不动了。
        .sheet(item: $viewing) { skill in
            SkillPreviewSheet(skill: skill) { viewing = nil }
        }
    }

    static func name(_ skill: LearnedSkill) -> String { skill.title.isEmpty ? skill.slug : skill.title }

    private func refresh() {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                (SkillStore.loadImported(), SkillStore.loadEvolved(), SkillStore.loadPlaybooks())
            }.value
            guard gen == refreshGeneration else { return }
            imported = result.0
            evolved = result.1
            playbooks = result.2
            loaded = true
        }
    }

    private func toggle(_ skill: LearnedSkill) {
        skill.active ? SkillStore.disable(skill) : SkillStore.enable(skill)
        refresh()
    }
}

/// 一行技能:名称与状态、一行简介;右边启停开关和更多操作。点名称查看全文。
private struct SkillRow: View {
    let skill: LearnedSkill
    let showOrigin: Bool
    let onView: () -> Void
    let onToggle: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: onView) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(ExtSkillsSection.name(skill))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(skill.active ? Color.primary : Color.secondary)
                            .underline(hovering, color: .secondary)
                            .lineLimit(1)
                        if showOrigin { SkillOriginBadge(origin: skill.origin) }
                        statusBadge
                        if skill.needsRefine {
                            SkillBadge(text: "待完善", color: .orange)
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }

            Toggle("", isOn: Binding(get: { skill.active }, set: { _ in onToggle() }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            SkillMoreButton(onView: onView, onReveal: onReveal, onDelete: onDelete)
        }
    }

    /// YAML 折叠写法没被解析时简介只剩一个「>」或「|」,这种不显示
    private var subtitle: String? {
        let text = skill.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.allSatisfy({ ">|-".contains($0) }) ? nil : text
    }

    /// 停用区的一律「已停用」;导入的不再标「已加载」(开关已经说明);蒸馏产物按状态显示。
    @ViewBuilder private var statusBadge: some View {
        if !skill.active {
            SkillBadge(text: "已停用", color: .secondary)
        } else if skill.origin != .installed {
            switch skill.status {
            case "verified": SkillBadge(text: "已验证", color: .green)
            case "adopted":  SkillBadge(text: "已采纳", color: .green)
            default:         SkillBadge(text: "草稿", color: .secondary)
            }
        }
    }
}

private struct SkillBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color.opacity(0.95))
    }
}

/// 行尾「…」:查看、在访达中显示、删除。弹出走 DropdownMenu,悬停有底色。
private struct SkillMoreButton: View {
    let onView: () -> Void
    let onReveal: () -> Void
    let onDelete: () -> Void
    @State private var anchor = PillAnchorBox()
    @State private var hovering = false

    var body: some View {
        Button(action: present) {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 24, height: 22)
                .background(PillAnchorView(box: anchor))
                .contentShape(Rectangle())
        }
        // 悬停自己记(菜单收起后要按鼠标位置重算),样式只取按下
        .buttonStyle(PhaseButtonStyle { [hovering] label, phase in
            label.background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(phase.pressed ? 0.1 + ButtonInk.pressStep : hovering ? 0.1 : 0)))
        })
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .waiTooltip("更多")
    }

    private func present() {
        guard let view = anchor.view else { return }
        DropdownMenu.present([
            DeskMenuItem(title: "查看", icon: "eye", action: onView),
            DeskMenuItem(title: "在访达中显示", icon: "folder", action: onReveal),
            DeskMenuItem(title: "删除…", icon: "trash", destructive: true, separatorBefore: true, action: onDelete),
        ], from: view)
    }
}

/// 小图标按钮,悬停时铺浅底;`spinning` 时换成转圈并停用。
struct HoverIconButton: View {
    let symbol: String
    var help: String? = nil
    var spinning = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if spinning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                }
            }
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
        }
        // 转圈时停用,转圈本身就是停用的样子,不再压暗
        .buttonStyle(PhaseButtonStyle(ownsDisabled: true) { label, phase in
            label
                .foregroundStyle(phase.hovering || phase.pressed ? .primary : .secondary)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(ButtonInk.fill(rest: 0, hover: 0.1, phase))))
        })
        .disabled(spinning)
        .waiTooltip(help)
    }
}
