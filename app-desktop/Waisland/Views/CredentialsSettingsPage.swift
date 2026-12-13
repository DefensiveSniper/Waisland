import SwiftUI

// MARK: - 设置 ▸ 凭证存储
//
// 一行一条凭证,点一行原地展开编辑,同一时间只展开一条。改的是工作副本,点头一行的「保存」才写进
// 列表与钥匙串,「还原」丢掉没保存的修改;带着修改去收起或换一条时先问一句。「添加凭证…」在列表
// 最前面展开一条空的,点「添加」才入库。编辑区用本页专用的浮动标签输入框(`FloatingLabelField`),
// 不复用设置里其他页的输入框。

struct CredentialsSettingsPage: View {
    /// 离屏快照用:不读本机存储与钥匙串,直接显示这几条(连同密码与 Key)
    static var previewDrafts: [CredentialDraft]?
    /// 离屏快照用:展开第一条
    static var previewExpandFirst = false
    /// 离屏快照用:把这个字段画成聚焦的样子(离屏窗口拿不到真实焦点)
    static var previewFocusedField: String?

    @State private var credentials: [Credential] = []
    @State private var query = ""
    /// 展开的那条已有凭证
    @State private var expanded: UUID?
    /// 正在新加一条(展开在列表最前面)
    @State private var adding = false
    /// 展开那条的工作副本
    @State private var draft = CredentialDraft()
    /// 展开时读出的那份:判断有没有改,「还原」回到它
    @State private var original = CredentialDraft()
    /// 有未保存修改时被拦下的那次切换,确认放弃后执行
    @State private var pendingSwitch: (() -> Void)?
    @State private var confirmDelete = false
    @State private var saveFailed = false
    @State private var reloadGeneration = 0
    @State private var expandGeneration = 0

    private var dirty: Bool { draft != original }
    private var shown: [Credential] { CredentialStore.filter(credentials, query: query) }
    /// 五项里至少填了一项才能保存(名称与备注不算)
    private var savable: Bool { !draft.filledFields.isEmpty }

    var body: some View {
        Form {
            Section {
                if adding {
                    VStack(alignment: .leading, spacing: 0) {
                        CredentialHeader(title: draft.name.isEmpty ? "新凭证" : draft.name,
                                         subtitle: subtitle(host: CredentialStore.host(of: draft.url)
                                                                ?? CredentialStore.host(of: draft.baseURL) ?? "",
                                                            account: draft.account),
                                         avatarSeed: draft.name, avatarID: nil, expanded: true,
                                         onToggle: { guarded(collapse) }) {
                            HStack(spacing: 8) {
                                Button("取消") { guarded(collapse) }
                                Button("添加", action: save)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!savable)
                            }
                        }
                        editor(existing: false)
                    }
                }
                ForEach(shown) { c in
                    if expanded == c.id {
                        VStack(alignment: .leading, spacing: 0) {
                            CredentialHeader(title: draft.name.isEmpty ? c.displayName : draft.name,
                                             subtitle: subtitle(host: c.host, account: c.account),
                                             avatarSeed: c.displayName, avatarID: c.id, expanded: true,
                                             onToggle: { guarded(collapse) }) {
                                HStack(spacing: 8) {
                                    if dirty { Button("还原") { draft = original; saveFailed = false } }
                                    Button("保存", action: save)
                                        .buttonStyle(.borderedProminent)
                                        .disabled(!dirty || !savable)
                                }
                            }
                            editor(existing: true)
                        }
                        // 删除确认挂在编辑区上:同一视图叠两个弹出出口会互相失效(见设置页的 sheet 坑)
                        .confirmationDialog("删除「\(draft.name.isEmpty ? "这条凭证" : draft.name)」？",
                                            isPresented: $confirmDelete) {
                            Button("删除", role: .destructive, action: delete)
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("密码与 Key 会一起从钥匙串里删掉，删了找不回来。")
                        }
                    } else {
                        CredentialHeader(title: c.displayName, subtitle: subtitle(host: c.host, account: c.account),
                                         avatarSeed: c.displayName, avatarID: c.id, expanded: false,
                                         onToggle: { guarded { expand(c) } }) { EmptyView() }
                    }
                }
                if !query.isEmpty, shown.isEmpty {
                    Text("没有找到「\(query)」")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                if !adding {
                    AddCredentialRow { guarded(startAdding) }
                }
            } header: {
                HStack(spacing: 10) {
                    Text(credentials.isEmpty ? "还没有凭证" : "已保存 \(credentials.count) 条")
                    Spacer(minLength: 10)
                    if !credentials.isEmpty {
                        SearchField(text: $query, prompt: "搜索名称或网址", count: query.isEmpty ? nil : shown.count)
                            .frame(width: 200)
                    }
                }
            }
            .listRowBackground(Color.settingsCard)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear {
            reload()
            if Self.previewExpandFirst, let first = credentials.first { expand(first) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .credentialsChanged)) { _ in reload() }
        .confirmationDialog("修改还没保存", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            Button("放弃修改", role: .destructive) {
                let next = pendingSwitch
                draft = original
                pendingSwitch = nil
                next?()
            }
            Button("继续编辑", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("「\(draft.name.isEmpty ? "这条凭证" : draft.name)」的修改还没保存，离开会丢掉这些修改。")
        }
    }

    // MARK: 编辑区

    private func editor(existing: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            field("名称", $draft.name)
            field("网址", $draft.url)
            HStack(alignment: .top, spacing: 12) {
                field("账号", $draft.account)
                field("密码", $draft.password, secure: true)
            }
            field("Base URL", $draft.baseURL, monospaced: true, error: FieldCheck.url(draft.baseURL))
            field("Key", $draft.key, secure: true)
            field("备注", $draft.note)
            if saveFailed {
                Text("写进钥匙串失败，没有保存。再点一次保存试试。")
                    .font(.system(size: 12))
                    .foregroundStyle(FieldInk.error)
            }
            if existing {
                HStack {
                    Spacer()
                    Button("删除这条凭证") { confirmDelete = true }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(FieldInk.error)
                }
            }
        }
        .padding(.leading, 36)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }

    private func field(_ label: String, _ text: Binding<String>, secure: Bool = false,
                       monospaced: Bool = false, error: String? = nil) -> some View {
        FloatingLabelField(label: label, text: text, secure: secure, monospaced: monospaced, error: error)
            .environment(\.fieldForceFocus, Self.previewFocusedField == label)
    }

    private func subtitle(host: String, account: String) -> String {
        switch (host.isEmpty, account.isEmpty) {
        case (false, false): return "\(host)，账号 \(account)"
        case (false, true): return host
        case (true, false): return "账号 \(account)"
        case (true, true): return "还没填网址"
        }
    }

    // MARK: 操作

    /// 有未保存修改时先确认,否则直接执行。
    private func guarded(_ action: @escaping () -> Void) {
        if (expanded != nil || adding) && dirty { pendingSwitch = action } else { action() }
    }

    private func expand(_ c: Credential) {
        if let preview = Self.previewDrafts {
            let loaded = preview.first { $0.id == c.id } ?? CredentialStore.draft(of: c)
            applyExpanded(c.id, draft: loaded)
            return
        }
        expandGeneration &+= 1
        let gen = expandGeneration
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                CredentialStore.draft(of: c)
            }.value
            guard gen == expandGeneration else { return }
            applyExpanded(c.id, draft: loaded)
        }
    }

    private func applyExpanded(_ id: UUID, draft loaded: CredentialDraft) {
        adding = false
        draft = loaded
        original = loaded
        saveFailed = false
        expanded = id
    }

    private func collapse() {
        expandGeneration &+= 1
        expanded = nil
        adding = false
        draft = CredentialDraft()
        original = CredentialDraft()
        saveFailed = false
    }

    private func startAdding() {
        collapse()
        query = ""
        adding = true
    }

    private func save() {
        guard savable, Self.previewDrafts == nil else { return }
        guard let stored = CredentialStore.save(draft, original: adding ? nil : original) else {
            saveFailed = true
            return
        }
        // 留在展开态:这一份就是库里的,头一行的「保存」随之变灰
        draft.id = stored.id
        original = draft
        adding = false
        expanded = stored.id
        saveFailed = false
        reload()
    }

    private func delete() {
        guard let id = expanded, Self.previewDrafts == nil else { return }
        CredentialStore.remove(id: id)
        collapse()
        reload()
    }

    private func reload() {
        if let preview = Self.previewDrafts {
            credentials = preview.map(Self.meta(of:))
            if let id = expanded, !credentials.contains(where: { $0.id == id }) { collapse() }
            return
        }
        reloadGeneration &+= 1
        let gen = reloadGeneration
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                CredentialStore.load()
            }.value
            guard gen == reloadGeneration else { return }
            credentials = loaded
            if let id = expanded, !credentials.contains(where: { $0.id == id }) { collapse() }
        }
    }

    private static func meta(of draft: CredentialDraft) -> Credential {
        var c = Credential()
        c.id = draft.id ?? UUID()
        c.name = draft.name
        c.url = draft.url
        c.account = draft.account
        c.baseURL = draft.baseURL
        c.note = draft.note
        c.hasPassword = !draft.password.isEmpty
        c.hasKey = !draft.key.isEmpty
        return c
    }
}

// MARK: - 一行的头

/// 一条凭证的头:头像、名称与「域名，账号」;收起时整行点开,展开时右边放提交按钮。
private struct CredentialHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    let avatarSeed: String
    /// 已存的那条用 id 取头像底色;新加的没有 id,用灰底
    let avatarID: UUID?
    let expanded: Bool
    let onToggle: () -> Void
    @ViewBuilder var accessory: Accessory
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onToggle) {
                HStack(spacing: 10) {
                    Text(String(avatarSeed.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(avatarID.map(ProviderPalette.avatar(for:)) ?? Color.white.opacity(0.18)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.system(size: 13, weight: .medium))
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            accessory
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
        .padding(.vertical, 3)
        .onHover { hovering = $0 }
    }
}

/// 列表末尾「添加凭证…」,悬停时加一层浅底。
private struct AddCredentialRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 26, height: 26)
                Text("添加凭证…")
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

// MARK: - 浮动标签输入框(本页专用)

/// 空着又没聚焦时,字段名就在框里当占位;聚焦或有内容后,字段名缩小浮到框的左上角、压在边线上
/// (那一小段边线由字段名的底色盖住)。只有一层细边框、不铺底;悬停边框变亮,聚焦变强调色,出错变红,
/// 出错时框下面写一句原因。密码与 Key 框内右边是与 `BoxSecretField` 同一颗眼睛。
private struct FloatingLabelField: View {
    let label: String
    @Binding var text: String
    var secure = false
    var monospaced = false
    var error: String?

    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var revealed = false
    @Environment(\.fieldForceFocus) private var forceFocus

    private static let height: CGFloat = 40
    private static let labelSize: CGFloat = 13
    private static let floatedSize: CGFloat = 11
    /// 字段名浮起后压住边线的那块底色:与设置卡片里控件行的底色一致
    private static let notch = Color.settingsCard

    private var focus: Bool { focused || forceFocus }
    private var floated: Bool { focus || !text.isEmpty }
    private var invalid: Bool { error != nil }

    private var edge: Color {
        if invalid { return FieldInk.error }
        if focus { return .accentColor }
        return .white.opacity(hovered ? 0.34 : 0.2)
    }

    private var labelColor: Color {
        if invalid && floated { return FieldInk.error }
        if focus { return .accentColor }
        return .white.opacity(floated ? 0.62 : 0.45)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                PlainInput(text: $text, prompt: "", secure: secure && !revealed,
                           monospaced: monospaced || (secure && revealed), focus: $focused)
                if secure {
                    SecretRevealButton(revealed: $revealed) {
                        DispatchQueue.main.async { focused = true }   // 换了输入框,焦点放回去
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(edge, lineWidth: focus || invalid ? 1 : 0.5))
            .overlay(alignment: .topLeading) { floatingLabel }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .simultaneousGesture(TapGesture().onEnded { focused = true })
            if let error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(FieldInk.error)
                    .padding(.leading, 12)
                    .transition(.opacity)
            }
        }
        .animation(FieldInk.state, value: floated)
        .animation(FieldInk.state, value: focus)
        .animation(FieldInk.state, value: hovered)
        .animation(FieldInk.state, value: invalid)
    }

    /// 字段名:静止时在框里垂直居中;浮起时缩到 11pt,中线压在上边线上。
    /// 用缩放而不是改字号,过渡才是连续的。
    private var floatingLabel: some View {
        let lineHeight: CGFloat = 16
        return Text(label)
            .font(.system(size: Self.labelSize))
            .foregroundStyle(labelColor)
            .frame(height: lineHeight)
            .padding(.horizontal, 4)
            .background(Self.notch.opacity(floated ? 1 : 0))
            .scaleEffect(floated ? Self.floatedSize / Self.labelSize : 1, anchor: .leading)
            .offset(x: 8, y: floated ? -lineHeight / 2 : (Self.height - lineHeight) / 2)
            .allowsHitTesting(false)
    }
}
