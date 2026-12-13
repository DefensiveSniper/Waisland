import SwiftUI

// MARK: - 设置 ▸ 模型 ▸ 模型提供商
//
// 分组列表，一行一家；点一行原地展开编辑（ProviderEditor），同一时间只展开一家。
// 编辑改的是工作副本，点头一行的「保存」才入库；带着未保存的修改去收起或换一家时先问一句。
// 末尾「添加模型提供商…」在列表下方打开三步向导（AddProviderWizard），点「添加」才入库。

struct ModelProvidersSection: View {
    /// 离屏快照与测试用：展开第一家、打开添加向导，或按模板直接添加一家。
    enum SnapshotState { case none, expandFirst, draft, addFromTemplate }
    static var snapshotState = SnapshotState.none

    /// 刚添加的那一家；模型页顶上的提示也读它
    var added: Binding<ProviderAddedNotice?> = .constant(nil)

    /// 工作副本：没展开或没改动时与库里一致
    @State private var providers: [ModelProvider] = []
    /// 库里已保存的版本
    @State private var saved: [ModelProvider] = []
    @State private var expanded: UUID?
    /// 添加向导开着
    @State private var adding = false
    /// 展开的那一家有没有未保存的修改（编辑区上报，含 Key）
    @State private var expandedDirty = false
    /// 有未保存修改时被拦下的那次切换，确认放弃后执行
    @State private var pendingSwitch: (() -> Void)?

    var body: some View {
        Section {
            ForEach(providers) { provider in
                if expanded == provider.id {
                    ProviderEditor(provider: binding(for: provider),
                                   saved: saved.first { $0.id == provider.id } ?? provider,
                                   onDirtyChange: { expandedDirty = $0 },
                                   onCollapse: { guarded { expanded = nil } },
                                   onDeleted: {
                                       expandedDirty = false
                                       expanded = nil
                                   })
                } else {
                    ProviderRow(provider: provider, justAdded: added.wrappedValue?.id == provider.id) {
                        guarded { expanded = provider.id }
                    }
                }
            }
            if !adding {
                AddProviderRow { guarded(startAdding) }
            }
        } header: {
            Text("模型提供商")
        }
        .listRowBackground(Color.settingsCard)
        .onAppear {
            ModelProviderMigration.run()
            reload()
            switch Self.snapshotState {
            case .none: break
            case .expandFirst: expanded = providers.first?.id
            case .draft: startAdding()
            case .addFromTemplate:
                let p = ModelProvider(name: "OpenAI", baseURL: "https://api.openai.com/v1", wireApi: "responses")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { _ = add(p, apiKey: "") }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .modelProvidersChanged)) { _ in
            reload()
        }
        .confirmationDialog("修改还没保存", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            Button("放弃修改", role: .destructive) {
                let next = pendingSwitch
                discardExpandedEdits()
                pendingSwitch = nil
                next?()
            }
            Button("继续编辑", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("「\(expandedName)」的修改还没保存，离开会丢掉这些修改。")
        }

        if adding {
            AddProviderWizard(onCancel: { adding = false }, onAdd: add)
        }
    }

    private var expandedName: String {
        providers.first { $0.id == expanded }?.name ?? ""
    }

    /// 展开的那一家有未保存修改时先确认，否则直接执行。
    private func guarded(_ action: @escaping () -> Void) {
        if expanded != nil && expandedDirty { pendingSwitch = action } else { action() }
    }

    private func discardExpandedEdits() {
        if let id = expanded, let i = providers.firstIndex(where: { $0.id == id }),
           let s = saved.first(where: { $0.id == id }) {
            providers[i] = s
        }
        expandedDirty = false
    }

    /// 库里变了（本页保存、岛上改用途、测试落盘）：正在编辑且有改动的那一家保留工作副本，其余跟库走。
    private func reload() {
        let latest = ModelProviderStore.load()
        let keep = expandedDirty ? providers.first { $0.id == expanded } : nil
        saved = latest
        providers = latest.map { p in keep.map { $0.id == p.id ? $0 : p } ?? p }
    }

    // 添加或删除后，旧编辑区在被移走前还会再读一次绑定；取不到时回落到最后的值，不强解包也不越界。
    private func binding(for provider: ModelProvider) -> Binding<ModelProvider> {
        Binding(get: { providers.first { $0.id == provider.id } ?? provider },
                set: { new in
                    if let i = providers.firstIndex(where: { $0.id == new.id }) { providers[i] = new }
                })
    }

    private func startAdding() {
        discardExpandedEdits()
        expanded = nil
        added.wrappedValue = nil
        adding = true
    }

    /// Key 先写进钥匙串并回读核对，成功才入库；失败时向导留着，由向导报错。
    /// 入库后向导收起，模型页回到顶部显示提示，新的一行标「已添加」。
    private func add(_ provider: ModelProvider, apiKey: String) -> Bool {
        var p = provider
        p.baseURL = ModelProvider.trimmedBase(p.baseURL)
        p.name = p.name.trimmingCharacters(in: .whitespaces)
        if p.name.isEmpty { p.name = p.host }
        guard ModelProviderStore.setApiKey(apiKey, for: p.id) else { return false }
        ModelProviderStore.add(p, apiKey: apiKey)
        adding = false
        reload()
        added.wrappedValue = ProviderAddedNotice(id: p.id, name: p.name, modelCount: p.enabledModels.count)
        return true
    }
}

/// 收起时的一行：头像、名称与主机、协议、模型数、测试状态、展开箭头。刚添加的标「已添加」。
struct ProviderRow: View {
    let provider: ModelProvider
    var justAdded = false
    let action: () -> Void

    var body: some View {
        ProviderHeader(provider: provider, expanded: false, onToggle: action) {
            HStack(spacing: 10) {
                if justAdded {
                    ProviderChip(text: "已添加", tint: .green, symbol: "checkmark")
                }
                ProviderChip(text: ProviderPalette.wireLabel(provider.wireApi))
                Text("\(provider.enabledModels.count) 个模型")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Circle().fill(ProviderPalette.status(provider.lastTestOK)).frame(width: 7, height: 7)
                    .waiTooltip(provider.lastTestOK.map { $0 ? "上次测试连通" : "上次测试没连通" } ?? "还没测试过")
            }
        }
    }
}

/// 一家提供商的头:点左边的名称或右边的箭头展开、收起;中间放状态或(展开时)提交按钮。
/// 中间的按钮不嵌在展开按钮里,各点各的。悬停时箭头加亮。
struct ProviderHeader<Accessory: View>: View {
    let provider: ModelProvider
    let expanded: Bool
    var collapsible = true
    let onToggle: () -> Void
    @ViewBuilder var accessory: Accessory
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    ProviderAvatar(provider: provider)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(provider.name.isEmpty ? "新提供商" : provider.name)
                            .font(.system(size: 13, weight: .medium))
                        Text(provider.baseURL.isEmpty ? "还没填地址" : provider.host)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(collapsible)
            accessory
            if collapsible {
                Button(action: onToggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(hovering ? .secondary : .tertiary)
                        .frame(width: 18, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .waiTooltip(expanded ? "收起" : "展开")
            }
        }
        .padding(.vertical, 3)
        .onHover { hovering = $0 }
    }
}

/// 列表末尾「添加模型提供商…」，悬停时加一层浅底。
private struct AddProviderRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 26, height: 26)
                Text("添加模型提供商…")
                Spacer()
            }
            .foregroundStyle(Color.accentColor)
            .contentShape(Rectangle())
        }
        // 加号那块浅底垫在行首 26×26 处,悬停、按下逐级加深
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .background(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.accentColor.opacity(ButtonInk.fill(rest: 0.16, hover: 0.26, phase)))
                        .frame(width: 26, height: 26)
                }
                .animation(.easeOut(duration: 0.12), value: phase.hovering)
        })
    }
}

struct ProviderAvatar: View {
    let provider: ModelProvider

    var body: some View {
        Text(String((provider.name.isEmpty ? "+" : provider.name).prefix(1)).uppercased())
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(ProviderPalette.avatar(for: provider.id)))
    }
}

struct ProviderChip: View {
    let text: String
    var tint: Color = .secondary
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            }
            Text(text)
        }
        .font(.system(size: 11))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(tint.opacity(0.45), lineWidth: 0.5))
        .fixedSize()
    }
}

/// 提供商列表用到的颜色与文案，取色以 Pantone 色卡为基准。
enum ProviderPalette {
    /// Pantone 7473 C / 2727 C / 7409 C / 7739 C / 7416 C / 3125 C
    private static let avatars: [Color] = [
        Color(red: 0x1E / 255, green: 0x9D / 255, blue: 0x8B / 255),
        Color(red: 0x30 / 255, green: 0x7F / 255, blue: 0xE2 / 255),
        Color(red: 0xF0 / 255, green: 0xB3 / 255, blue: 0x23 / 255),
        Color(red: 0x31 / 255, green: 0x9B / 255, blue: 0x42 / 255),
        Color(red: 0xE5 / 255, green: 0x55 / 255, blue: 0x4F / 255),
        Color(red: 0x00 / 255, green: 0xAE / 255, blue: 0xC7 / 255),
    ]
    /// Pantone 7409 C,标「未保存」
    static let unsaved = Color(red: 0xF0 / 255, green: 0xB3 / 255, blue: 0x23 / 255)

    // id 字符做稳定散列(hashValue 每次启动会变)
    static func avatar(for id: UUID) -> Color {
        let sum = id.uuidString.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return avatars[sum % avatars.count]
    }

    static func status(_ ok: Bool?) -> Color {
        switch ok {
        case true?:  return .green
        case false?: return .red
        case nil:    return Color.secondary.opacity(0.5)
        }
    }

    static func wireLabel(_ wire: String) -> String {
        wire == ModelProvider.autoWire ? "自动" : WireRouting.label(wire)
    }
}
