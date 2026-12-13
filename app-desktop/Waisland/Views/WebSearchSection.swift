import SwiftUI

// MARK: - 设置 ▸ 模型 ▸ 联网搜索
//
// 按顺序依次尝试已填 Key 的检索服务，失败或限流时自动回退下一项。
// Key 走钥匙串（非明文 plist），保存后经环境变量下发给内核。
struct WebSearchSection: View {
    private static let googleID = "google"
    private static let braveID = "brave"
    private static let doubaoID = "doubao"

    @State private var dEnabled = true
    @State private var dOrder = WebSearchSettings.canonicalProviders
    @State private var dGoogleKey = ""
    @State private var dBraveKey = ""
    @State private var dDoubaoKey = ""
    @State private var googleEditing = false
    @State private var braveEditing = false
    @State private var doubaoEditing = false

    @State private var sEnabled = true
    @State private var sOrder = WebSearchSettings.canonicalProviders
    @State private var sGoogleKey = ""
    @State private var sBraveKey = ""
    @State private var sDoubaoKey = ""
    @State private var savedFlash = false

    private var dirty: Bool {
        dEnabled != sEnabled || dOrder != sOrder
            || dGoogleKey != sGoogleKey || dBraveKey != sBraveKey || dDoubaoKey != sDoubaoKey
    }

    var body: some View {
        Section {
            Toggle("启用联网搜索", isOn: $dEnabled)
            if dEnabled {
                ForEach(Array(dOrder.enumerated()), id: \.element) { index, providerID in
                    providerRow(providerID, index: index)
                }
            }
        } header: {
            Text("联网搜索")
        } footer: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Spacer()
                if dirty && !savedFlash {
                    Text("未保存").font(.caption).foregroundStyle(.orange)
                }
                Button(savedFlash ? "已保存 ✓" : "保存") { save() }
                    .controlSize(.small).disabled(savedFlash || !dirty)
            }
            .padding(.top, 4)
        }
        .listRowBackground(Color.settingsCard)
        .onAppear { loadDrafts() }
    }

    private func providerRow(_ id: String, index: Int) -> some View {
        let canUp = index > 0
        let canDown = index + 1 < dOrder.count
        return HStack(spacing: 8) {
            HStack(spacing: 0) {
                HoverIconButton(symbol: "chevron.up", help: "上移优先级") {
                    move(at: index, offset: -1)
                }
                .opacity(canUp ? 1 : 0.3)
                .disabled(!canUp)
                HoverIconButton(symbol: "chevron.down", help: "下移优先级") {
                    move(at: index, offset: 1)
                }
                .opacity(canDown ? 1 : 0.3)
                .disabled(!canDown)
            }
            SecretField(
                label(for: id),
                caption: caption(for: id),
                text: keyBinding(for: id),
                editing: editingBinding(for: id)
            )
        }
    }

    private func move(at index: Int, offset: Int) {
        let target = index + offset
        guard dOrder.indices.contains(index), dOrder.indices.contains(target) else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            dOrder.swapAt(index, target)
        }
    }

    private func label(for id: String) -> String {
        switch id {
        case Self.googleID: return "Google（Gemini）API Key"
        case Self.braveID:  return "Brave API Key"
        case Self.doubaoID: return "豆包搜索 API Key"
        default:            return id
        }
    }

    private func caption(for id: String) -> String {
        switch id {
        case Self.googleID: return "Google Search grounding，默认最高优先级，全模型通用。"
        case Self.braveID:  return "擅长英文与技术资料，可作回退。"
        case Self.doubaoID: return "擅长中文与近期资讯，可作回退。"
        default:            return ""
        }
    }

    private func keyBinding(for id: String) -> Binding<String> {
        switch id {
        case Self.googleID: return $dGoogleKey
        case Self.braveID:  return $dBraveKey
        default:            return $dDoubaoKey
        }
    }

    private func editingBinding(for id: String) -> Binding<Bool> {
        switch id {
        case Self.googleID: return $googleEditing
        case Self.braveID:  return $braveEditing
        default:            return $doubaoEditing
        }
    }

    private func loadDrafts() {
        let defaults = UserDefaults.standard
        sEnabled = defaults.bool(forKey: SettingsKeys.webSearchEnabled)
        sOrder = WebSearchSettings.normalizedOrder(defaults.nonEmpty(SettingsKeys.webSearchProviders))
        sGoogleKey = ProviderSecret.webSearchApiKey(provider: Self.googleID) ?? ""
        sBraveKey = ProviderSecret.webSearchApiKey(provider: Self.braveID) ?? ""
        sDoubaoKey = ProviderSecret.webSearchApiKey(provider: Self.doubaoID) ?? ""

        dEnabled = sEnabled
        dOrder = sOrder
        dGoogleKey = sGoogleKey
        dBraveKey = sBraveKey
        dDoubaoKey = sDoubaoKey
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(dEnabled, forKey: SettingsKeys.webSearchEnabled)
        defaults.set(dOrder.joined(separator: ","), forKey: SettingsKeys.webSearchProviders)
        ProviderSecret.setWebSearchApiKey(dGoogleKey, provider: Self.googleID)
        ProviderSecret.setWebSearchApiKey(dBraveKey, provider: Self.braveID)
        ProviderSecret.setWebSearchApiKey(dDoubaoKey, provider: Self.doubaoID)

        loadDrafts()
        googleEditing = false
        braveEditing = false
        doubaoEditing = false
        savedFlash = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { savedFlash = false }
    }
}
