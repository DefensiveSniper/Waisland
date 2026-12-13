import SwiftUI

/// Computer Use 设置页中的 Playbook 管理区，负责加载、预览和状态变更。
struct ComputerPlaybookSettingsSection: View {
    @State private var playbooks: [LearnedSkill] = []
    @State private var viewingPlaybook: LearnedSkill?

    var body: some View {
        Section {
            if playbooks.isEmpty {
                Text("还没有 Playbook。使用 /teach 演示一次即可生成草稿。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            CappedScrollList(data: playbooks) { playbook in
                playbookRow(playbook)
            }
        } header: {
            Text("Computer Playbook")
        } footer: {
            Text("草稿立即可用，WAI 每次照着做完后会按实际走通的路径修订它。采纳表示你认可这份指南。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .listRowBackground(Color.settingsCard)
        .onAppear(perform: refresh)
        .sheet(item: $viewingPlaybook) { playbook in
            ComputerPlaybookPreviewSheet(
                playbook: playbook,
                onClose: { viewingPlaybook = nil },
                onMutation: {
                    viewingPlaybook = nil
                    refresh()
                }
            )
        }
    }

    /// 构造一条 Playbook 管理行。
    private func playbookRow(_ playbook: LearnedSkill) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(playbook.title.isEmpty ? playbook.slug : playbook.title)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                    ComputerPlaybookBadge()
                    TrustBadge(trust: playbook.trust)
                }
                if !playbook.subtitle.isEmpty {
                    Text(playbook.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                scoreSummary(playbook)
            }
            Spacer()
            Button("查看") { viewingPlaybook = playbook }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.blue.opacity(0.9))
            if playbook.active && !playbook.adopted {
                Button("采纳") { mutate(playbook, using: SkillStore.adopt) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.green.opacity(0.9))
            }
            if playbook.active {
                Button("停用") { mutate(playbook, using: SkillStore.disable) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Button("启用") { mutate(playbook, using: SkillStore.enable) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
            }
            Button("删除") { mutate(playbook, using: SkillStore.delete) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.red.opacity(0.85))
        }
    }

    /// 显示 Playbook 的反馈与实战状态；没有数据时不占空间。
    @ViewBuilder
    private func scoreSummary(_ playbook: LearnedSkill) -> some View {
        if playbook.thumbsUp > 0 || playbook.thumbsDown > 0
            || playbook.execRate != nil || playbook.needsRefine {
            HStack(spacing: 6) {
                if playbook.thumbsUp > 0 {
                    Text("👍\(playbook.thumbsUp)").foregroundStyle(.green)
                }
                if playbook.thumbsDown > 0 {
                    Text("👎\(playbook.thumbsDown)").foregroundStyle(.orange)
                }
                if let rate = playbook.execRate {
                    Text("实战 \(Int((rate * 100).rounded()))%")
                        .foregroundStyle(rate >= 0.8 ? .green : (rate < 0.5 ? .orange : .secondary))
                }
                if playbook.needsRefine {
                    Text("建议重录/完善").foregroundStyle(.orange.opacity(0.9))
                }
            }
            .font(.system(size: 9.5))
        }
    }

    /// 执行 Playbook 状态变更并立即刷新列表。
    private func mutate(_ playbook: LearnedSkill, using action: (LearnedSkill) -> Void) {
        action(playbook)
        refresh()
    }

    /// 在后台读取 Playbook，避免设置页切换时同步扫盘。
    private func refresh() {
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                SkillStore.loadPlaybooks()
            }.value
            playbooks = loaded
        }
    }
}

/// Computer Playbook 的只读预览与启用状态操作。
private struct ComputerPlaybookPreviewSheet: View {
    let playbook: LearnedSkill
    let onClose: () -> Void
    let onMutation: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(playbook.title.isEmpty ? playbook.slug : playbook.title)
                    .font(.headline)
                ComputerPlaybookBadge()
                TrustBadge(trust: playbook.trust)
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(playbook.body.isEmpty ? "(空)" : playbook.body)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 240)
            HStack {
                Text("来源演示：\(playbook.source)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if playbook.active {
                    if !playbook.adopted {
                        Button("采纳") {
                            SkillStore.adopt(playbook)
                            onMutation()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("停用") {
                        SkillStore.disable(playbook)
                        onMutation()
                    }
                } else {
                    Button("启用") {
                        SkillStore.enable(playbook)
                        onMutation()
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}
