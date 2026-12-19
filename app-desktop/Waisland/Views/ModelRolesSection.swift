import SwiftUI
import AppKit

// MARK: - 设置 ▸ 模型 ▸ 按用途选择模型
//
// 对话、生图、后台摘要、蒸馏四个用途各选一对「提供商 + 模型」，下拉按提供商分组、只列勾选过的模型。
// 选择经 ModelRoles 回写成内核与后台工具读取的键，读取方不用改。

struct ModelRolesSection: View {
    @State private var providers: [ModelProvider] = []

    var body: some View {
        Section {
            ForEach(ModelRole.allCases) { role in
                ModelRoleRow(role: role, providers: providers)
            }
        } header: {
            Text("按用途选择模型")
        }
        .listRowBackground(Color.settingsCard)
        .onAppear { providers = ModelProviderStore.load() }
        .onReceive(NotificationCenter.default.publisher(for: .modelProvidersChanged)) { _ in
            providers = ModelProviderStore.load()
        }
    }
}

private struct ModelRoleRow: View {
    let role: ModelRole
    let providers: [ModelProvider]
    @AppStorage private var providerID: String
    @AppStorage private var model: String
    /// 只有后台两个用途显示；对话模型这里读写一个无人消费的哨兵键。
    @AppStorage private var effort: String

    init(role: ModelRole, providers: [ModelProvider]) {
        self.role = role
        self.providers = providers
        _providerID = AppStorage(wrappedValue: "", role.providerKey)
        _model = AppStorage(wrappedValue: "", role.modelKey)
        _effort = AppStorage(wrappedValue: "", role.effortKey ?? "modelRole.effort.unused")
    }

    private var provider: ModelProvider? {
        providers.first { $0.id.uuidString == providerID }
    }
    private var following: Bool { role.canFollowChat && provider == nil }

    var body: some View {
        HStack(spacing: 10) {
            Text(role.title)
            Spacer(minLength: 12)
            ModelChoiceButton(followLabel: role.canFollowChat ? "跟随对话模型" : nil,
                              canClear: role.canClear, providers: providers, provider: provider,
                              model: model, following: following) { pid, m in
                ModelRoles.select(role, providerID: pid, model: m)
            }
            effortColumn
        }
        .frame(minHeight: 20)   // 与系统弹出按钮同高,行距同其它设置行
    }

    /// 固定宽度一列，三行的模型按钮右缘对齐。
    @ViewBuilder private var effortColumn: some View {
        Group {
            if role.effortKey != nil {
                DropdownPicker(selection: $effort,
                               options: [("", EffortCatalog.defaultLabel)] + EffortCatalog.levels.map { ($0, $0) })
                .fixedSize()
                .disabled(following || model.isEmpty)
                .waiTooltip(following ? "跟随对话模型时用默认强度" : "推理强度")
            }
        }
        .frame(width: 84, alignment: .trailing)
    }
}

/// 设置页的模型选择按钮：左边提供商小标签、右边模型名，点开是按提供商分组的原生菜单。
struct ModelChoiceButton: View {
    let followLabel: String?
    let canClear: Bool
    let providers: [ModelProvider]
    let provider: ModelProvider?
    let model: String
    let following: Bool
    let onSelect: (UUID?, String) -> Void
    @State private var anchor = PillAnchorBox()
    @State private var hovering = false

    var body: some View {
        DropdownButton(anchor: anchor, hovering: $hovering, action: present) {
            if following, let followLabel {
                Text(followLabel).lineLimit(1)
            } else if let provider {
                Text(provider.name)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.45), lineWidth: 0.5))
                    .lineLimit(1)
                Text(model.isEmpty ? "未选择模型" : model).lineLimit(1)
            } else if followLabel != nil && !model.isEmpty {
                Text(model).lineLimit(1)
            } else {
                Text(providers.isEmpty ? "先在下面添加提供商" : (canClear ? "未配置" : "未选择"))
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(providers.isEmpty && (following || followLabel == nil))
    }

    private func present() {
        guard let view = anchor.view else { return }
        var items: [DeskMenuItem] = []
        if let followLabel {
            items.append(.choice(followLabel, checked: following) { onSelect(nil, "") })
        } else if canClear {
            items.append(.choice("不配置", checked: provider == nil) { onSelect(nil, "") })
        }
        for p in providers where !p.enabledModels.isEmpty {
            items.append(.header(p.name, separatorBefore: !items.isEmpty))
            for m in p.enabledModels {
                let on = !following && provider?.id == p.id && model == m
                items.append(.choice(m, checked: on) { onSelect(p.id, m) })
            }
        }
        DropdownMenu.present(items, from: view)
    }
}
