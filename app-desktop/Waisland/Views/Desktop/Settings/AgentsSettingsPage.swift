import SwiftUI

/// 设置 ▸ 智能体:Claude Code、Codex、DeepSeek Harness 各一行,显示实时上报的状态并安装或卸载 hook。
struct AgentsSettingsPage: View {
    @Environment(\.agentSettingsContext) private var injected

    var body: some View {
        let injected = injected
        AgentsSettingsContent { injected ?? .live() }
    }
}

private enum AgentInk {
    static let green = Color(red: 0x00 / 255, green: 0xA6 / 255, blue: 0x51 / 255)    // 354 C
    static let ok = WaiInk.done
    static let pending = WaiInk.waiting
    static let off = WaiInk.mute
    static let problem = Color(red: 0xF8 / 255, green: 0x48 / 255, blue: 0x5E / 255)  // 1785 C
    static let actionFill = WaiInk.running.opacity(0.2)
    static let actionText = Color(red: 0x8D / 255, green: 0xC8 / 255, blue: 0xEA / 255)  // 291 C
    static let rowFill = Color.white.opacity(0.045)
    static let rowLine = Color.white.opacity(0.07)
}

private struct AgentsSettingsContent: View {
    @StateObject private var model: AgentSettingsModel

    init(makeContext: @escaping () -> AgentSettingsContext) {
        _model = StateObject(wrappedValue: AgentSettingsModel(context: makeContext()))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsGroupCard {
                    AgentRow(model: model, kind: .claude)
                    Rectangle().fill(AgentInk.rowLine).frame(height: 1)
                    AgentRow(model: model, kind: .codex)
                    Rectangle().fill(AgentInk.rowLine).frame(height: 1)
                    AgentRow(model: model, kind: .deepseek)
                }

                Text("装上实时上报后，本机任何地方开的会话都会出现在首页。hook 只追加 WAI 自己的条目，卸载时也只删它们。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 26)
            .padding(.bottom, 22)
        }
        .task { model.refreshHooks() }
        .sheet(item: $model.pendingChange) { change in
            HookChangeSheet(change: change, display: model.context.display,
                            onConfirm: { model.confirm(change) },
                            onCancel: { model.pendingChange = nil })
        }
    }
}

/// 设计稿里的分组卡片:浅底、细边、圆角 12,行与行之间一条细线。
struct SettingsGroupCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 16)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AgentInk.rowFill))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(SettingsInk.hairline))
    }
}

// MARK: - 一行智能体

private struct AgentRow: View {
    @ObservedObject var model: AgentSettingsModel
    let kind: AgentKind

    private var source: HookSource { HookSource(rawValue: kind.rawValue) ?? .claude }
    private var name: String { kind == .deepseek ? "DeepSeek Harness" : kind.displayName }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 12) {
                AgentMark(kind: kind, size: 22)
                Text(name).font(.system(size: 13.5, weight: .semibold))
                Spacer(minLength: 8)
            }
            Group {
                HookStatusRow(model: model, source: source)
                if let message = model.hookMessages[source] {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 34)
        }
        .padding(.vertical, 12)
    }
}

// MARK: - 实时上报

private struct HookStatusRow: View {
    @ObservedObject var model: AgentSettingsModel
    let source: HookSource

    var body: some View {
        let line = model.statusLine(source)
        HStack(spacing: 6) {
            dot(line.tone)
            Text(line.text)
                .font(.system(size: 11.5))
                .foregroundStyle(textColor(line.tone))
                .lineLimit(2)
                .waiTooltip(line.detail ?? "")
            if let action = line.action {
                Button(HookStatusLine.actionTitle(action, source: source)) {
                    model.prepare(.install, for: source)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(AgentInk.actionText)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(AgentInk.actionFill))
                .waiTooltip(actionHelp)
            }
            if line.canUninstall {
                Button("卸载") { model.prepare(.uninstall, for: source) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.horizontal, 4)
            }
        }
    }

    private var actionHelp: String {
        switch source {
        case .claude: return "往 Claude Code 的用户设置追加 WAI 的 hook；写入前先看改动"
        case .codex: return "往 Codex 的 hooks.json 追加 WAI 的 hook；下次打开 Codex 时需要你确认信任"
        case .deepseek: return "在 DeepSeek Harness 的 profile 末尾追加一段 WAI 受管块，挂上 WAI 自带的上报插件；重启 Harness 后生效"
        }
    }

    @ViewBuilder private func dot(_ tone: HookStatusLine.Tone) -> some View {
        switch tone {
        case .ok: Circle().fill(AgentInk.ok).frame(width: 6, height: 6)
        case .pending: Circle().fill(AgentInk.pending).frame(width: 6, height: 6)
        case .problem: Circle().fill(AgentInk.problem).frame(width: 6, height: 6)
        case .off: Circle().strokeBorder(AgentInk.off, lineWidth: 1.3).frame(width: 6, height: 6)
        }
    }

    private func textColor(_ tone: HookStatusLine.Tone) -> Color {
        switch tone {
        case .ok: return Color.white.opacity(0.72)
        case .pending: return AgentInk.pending
        case .off: return Color.white.opacity(0.64)
        case .problem: return AgentInk.problem
        }
    }
}

/// 写配置前的确认:改哪些文件、逐行改动、附带影响;点「写入」才落盘。
private struct HookChangeSheet: View {
    let change: HookChange
    let display: (String) -> String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(change.title).font(.system(size: 15, weight: .semibold))
            Text(change.explanation)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 3) {
                Text("要改的文件").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ForEach(change.plan.files.filter { !$0.isNoop }, id: \.url) { file in
                    Text(display(file.url.path))
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(change.plan.diff.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                        diffLine(line)
                    }
                }
                .padding(10)
                .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black.opacity(0.3)))

            ForEach(change.plan.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(AgentInk.pending)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("写入前会在原文件旁边留一份备份（文件名带 .wai-backup-时间）。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(change.kind == .install ? "写入" : "卸载", action: onConfirm)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 540)
    }

    private func diffLine(_ line: String) -> some View {
        let color: Color
        if line.hasPrefix("+ ") {
            color = WaiInk.done
        } else if line.hasPrefix("- ") {
            color = AgentInk.problem
        } else if line.hasPrefix("新建 ") || line.hasPrefix("修改 ") || line.hasPrefix("删除 ") {
            color = .primary
        } else {
            color = .secondary
        }
        return Text(line.isEmpty ? " " : line)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(color)
            .fixedSize()
    }
}
