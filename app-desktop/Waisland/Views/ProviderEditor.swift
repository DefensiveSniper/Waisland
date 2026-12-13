import SwiftUI

// MARK: - 设置 ▸ 模型 ▸ 一家提供商展开后的编辑区
//
// body 里每个顶层视图都是 Form 的一行，生命周期修饰只挂第一行（头一行）。
//
// 操作逻辑：所有修改先落在工作副本上（名称、地址、协议、Key、模型勾选），点头一行的「保存」才一次
// 写进提供商列表和钥匙串，Key 写完回读核对；「还原」丢掉未保存的修改。测试与获取模型用的是表单里
// 当前填的值：配置没改动时结果直接存下，有改动时跟着这批修改一起等「保存」。
// 保存、还原这类提交按钮放在头一行，展开后不用往下翻就能点到。测试要指定一个模型：「测试模型」一行
// 填模型名(也能从勾选的模型里挑)，结论写在这一行下面；「获取模型」在模型标题行「手动添加」右边，
// 结论写在标题行下面。新增提供商走 AddProviderWizard，不经过这里。

struct ProviderEditor: View {
    /// 一次请求或提交的结论:测试与保存的写在「测试模型」下面,获取模型的写在模型标题行下面。
    struct Feedback: Equatable {
        enum Tone { case progress, success, failure }
        let tone: Tone
        let text: String
    }

    /// 离屏快照用：展开时直接显示这条结论，不发任何请求。
    static var previewFeedback: Feedback?

    /// 工作副本（列表那一行跟着它实时显示）
    @Binding var provider: ModelProvider
    /// 库里已保存的这一家
    let saved: ModelProvider
    let onDirtyChange: (Bool) -> Void
    /// 收起（有未保存修改时由列表先确认）
    let onCollapse: () -> Void
    let onDeleted: () -> Void

    @State private var apiKey = ""
    /// 钥匙串里这一家当前存的 Key（展开时读一次，保存后更新）
    @State private var savedKey = ""
    @State private var search = ""
    @State private var manualModel: String?
    @State private var fetching = false
    @State private var testing = false
    @State private var feedback: Feedback?
    @State private var fetchFeedback: Feedback?
    /// 测试用的模型;展开时默认勾选里第一个能对话的
    @State private var testModel = ""
    @State private var confirmDelete = false
    @State private var justSaved = false
    @State private var keyEditing = false
    /// 测试把探出的协议写回时置位：那次协议变化不清掉刚得到的测试结论。
    @State private var keepTestResult = false
    /// 展开时从钥匙串读 Key 置位：那次 Key 变化不是修改，不清掉「已添加」这类结论。
    @State private var keyJustLoaded = false


    /// 编辑区各行缩进到名称那一列，看得出是这一家的内容。
    private static let indent: CGFloat = 36

    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasURL: Bool { !provider.baseURL.trimmingCharacters(in: .whitespaces).isEmpty }
    private var busy: Bool { testing || fetching }

    /// 有没有没保存的修改。测试结论不算修改。
    private var isDirty: Bool {
        var a = provider, b = saved
        a.lastTestOK = nil; b.lastTestOK = nil
        return a != b || trimmedKey != savedKey
    }

    /// 「测试模型」下面那一行：在途的测试优先，其次是最近一次的结论。
    private var status: Feedback? {
        if testing { return Feedback(tone: .progress, text: "正在用 \(testModel.trimmingCharacters(in: .whitespaces)) 测试…") }
        return feedback
    }

    /// 模型标题行下面那一行
    private var fetchStatus: Feedback? {
        if fetching { return Feedback(tone: .progress, text: "正在获取模型列表…") }
        return fetchFeedback
    }

    /// 「测试模型」的下拉候选:勾选了的里面能对话的
    private var testOptions: [String] { AddProviderWizard.testCandidates(provider.enabledModels) }

    var body: some View {
        headerRow
            .onAppear {
                loadKey()
                if testModel.isEmpty { testModel = testOptions.first ?? provider.models.first ?? "" }
                if let preview = Self.previewFeedback { feedback = preview }
            }
            // 换了测试模型,上一次的结论不再算数(展开时填默认值那次不算)
            .onChange(of: testModel) { old, _ in if !old.isEmpty { feedback = nil } }
            .onChange(of: provider.baseURL) { invalidateTest() }
            .onChange(of: provider.wireApi) {
                if keepTestResult { keepTestResult = false } else { invalidateTest() }
            }
            .onChange(of: apiKey) {
                if keyJustLoaded { keyJustLoaded = false } else { invalidateTest() }
            }
            .onChange(of: isDirty) { _, dirty in
                if dirty { justSaved = false }
                onDirtyChange(dirty)
            }
        InlineField("名称", text: $provider.name, prompt: provider.host.isEmpty ? "例如 cpa" : provider.host)
            .padding(.leading, Self.indent)
        InlineField("Base URL", text: $provider.baseURL, prompt: "https://api.example.com/v1",
                    error: FieldCheck.url(provider.baseURL))
            .padding(.leading, Self.indent)
        SettingRow {
            SlidingSegments(items: WireRouting.segments,
                            selection: $provider.wireApi)
        } label: {
            SettingLabel(title: "协议", caption: provider.wireApi == ModelProvider.autoWire ? "按模型名自动选择。" : nil)
        }
        .padding(.leading, Self.indent)
        keyRow
            .padding(.leading, Self.indent)
        connectionRow
            .padding(.leading, Self.indent)
        modelsRow
            .padding(.leading, Self.indent)
        deleteRow
            .padding(.leading, Self.indent)
    }

    // MARK: 行

    /// 头一行：名称与主机、提交状态、提交按钮。点名称或右边箭头收起。
    private var headerRow: some View {
        ProviderHeader(provider: provider, expanded: true, onToggle: onCollapse) {
            HStack(spacing: 8) {
                commitChip
                if isDirty { Button("还原", action: revert) }
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isDirty || !hasURL)
                    .keyboardShortcut("s", modifiers: .command)
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder private var commitChip: some View {
        if isDirty {
            ProviderChip(text: "未保存", tint: ProviderPalette.unsaved)
        } else if justSaved {
            ProviderChip(text: "已保存", tint: .green, symbol: "checkmark")
        }
    }

    /// 不在输入时显示「前 5 位…后 4 位」，好跟网关后台对得上。输入直接进工作副本，
    /// 这一行的「保存」只是收起，写进钥匙串仍靠头一行的「保存」。
    private var keyRow: some View {
        SecretField("API Key", text: $apiKey, editing: $keyEditing)
    }

    /// 指定一个模型测试:填模型名或从勾选的模型里挑,结论写在这一行下面。
    private var connectionRow: some View {
        VStack(alignment: .leading, spacing: 7) {
            InlineField("测试模型", text: $testModel, prompt: "输入模型名",
                        suggestions: testOptions.isEmpty ? [] : [FieldSuggestions(title: nil, items: testOptions)]) {
                Button("测试", action: runTest)
                    .controlSize(.small)
                    .disabled(busy || !hasURL || testModel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let status {
                FeedbackLine(feedback: status)
            }
        }
        .padding(.vertical, 2)
        .animation(.easeOut(duration: 0.15), value: status)
    }

    private var modelsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("模型")
                if !provider.models.isEmpty {
                    Text("已勾选 \(provider.enabledModels.count) 个，共 \(provider.models.count) 个")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("手动添加") { manualModel = "" }
                    .disabled(manualModel != nil)
                Button(fetching ? "获取中…" : "获取模型", action: fetchModels)
                    .disabled(busy || !hasURL)
            }
            .controlSize(.small)
            if let fetchStatus {
                FeedbackLine(feedback: fetchStatus)
            }
            if manualModel != nil { manualRow }
            modelList
            Text("只有勾选的模型会出现在用途下拉和岛上的模型菜单里。")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .animation(.easeOut(duration: 0.15), value: fetchStatus)
    }

    private var manualRow: some View {
        HStack(spacing: 8) {
            BoxField(text: Binding(get: { manualModel ?? "" }, set: { manualModel = $0 }),
                     prompt: "模型名，例如 gpt-5.5", onSubmit: addManualModel)
            Button("添加", action: addManualModel)
                .disabled((manualModel ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            Button("取消") { manualModel = nil }
        }
        .controlSize(.small)
    }

    private var modelList: some View {
        let filtered = search.isEmpty
            ? provider.models
            : provider.models.filter { $0.localizedCaseInsensitiveContains(search) }
        let inUse = inUseTitles()
        let enabled = Set(provider.enabled)
        let rows = filtered.map {
            ModelCheckList.Row(id: $0, on: enabled.contains($0), lockedBy: inUse[$0],
                               wire: provider.resolvedWire(for: $0))
        }
        let anyOff = rows.contains { !$0.on && $0.lockedBy == nil }
        let anyOn = rows.contains { $0.on && $0.lockedBy == nil }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                SearchField(text: $search, prompt: "搜索模型", count: search.isEmpty ? nil : rows.count)
                if !rows.isEmpty {
                    Button("全选") { setAll(true, in: rows) }
                        .disabled(!anyOff)
                    Button("取消全选") { setAll(false, in: rows) }
                        .disabled(!anyOn)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .waiTooltip(search.isEmpty ? "" : "只作用于搜索结果")
            .padding(8)
            Divider()
            if provider.models.isEmpty {
                Text("填好 API Key 后点「获取模型」，或手动添加模型名。")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                ModelCheckList(rows: rows, onToggle: toggleModel).equatable()
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.settingsCard))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private var deleteRow: some View {
        let users = ModelRoles.roles(using: provider.id)
        let chatUses = users.contains(.chat)
        return HStack(spacing: 10) {
            Button("删除这家提供商…") { confirmDelete = true }
                .controlSize(.small)
                .foregroundStyle(chatUses ? Color.secondary : .red)
                .disabled(chatUses)
            if chatUses {
                Text("对话模型在用它，先在上面换一家再删。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .confirmationDialog("删除「\(provider.name)」？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) {
                ModelProviderStore.remove(id: provider.id)
                onDeleted()
            }
        } message: {
            Text(deleteDialogMessage(users: users))
        }
    }

    private func deleteDialogMessage(users: [ModelRole]) -> String {
        guard !users.isEmpty else { return "它的地址、Key 和模型清单都会清掉。" }
        let follow = users.filter(\.canFollowChat)
        let cleared = users.filter(\.canClear)
        var parts: [String] = []
        if !cleared.isEmpty {
            parts.append("\(cleared.map(\.title).joined(separator: "、"))将被清空")
        }
        if !follow.isEmpty {
            parts.append("\(follow.map(\.title).joined(separator: "、"))将改为跟随对话模型")
        }
        return "删除后，\(parts.joined(separator: "，"))。"
    }

    // MARK: 动作

    /// 模型 id → 「对话模型、蒸馏模型」这样的用途名，在用的模型锁住勾选。
    private func inUseTitles() -> [String: String] {
        var map: [String: [String]] = [:]
        for role in ModelRole.allCases where ModelRoles.providerID(role) == provider.id {
            map[ModelRoles.model(role), default: []].append(role.title)
        }
        return map.mapValues { $0.joined(separator: "、") }
    }

    private func loadKey() {
        savedKey = ModelProviderStore.apiKey(for: provider.id)
        if apiKey != savedKey { keyJustLoaded = true }   // 值没变就不会触发 onChange,别留着吞掉下一次真修改
        apiKey = savedKey
        onDirtyChange(isDirty)
    }

    private static let keychainFailure = "Key 没能存进钥匙串。若弹出钥匙串授权框请点「允许」，再试一次。"

    /// 一次写入提供商记录和 Key，Key 回读核对；写不进钥匙串就停在编辑态并报错。
    private func save() {
        guard isDirty, hasURL else { return }
        var p = provider
        p.baseURL = ModelProvider.trimmedBase(p.baseURL)
        p.name = p.name.trimmingCharacters(in: .whitespaces)
        if p.name.isEmpty { p.name = p.host }
        let key = trimmedKey
        guard ModelProviderStore.setApiKey(key, for: p.id) else {
            feedback = Feedback(tone: .failure, text: Self.keychainFailure)
            return
        }
        savedKey = key
        apiKey = key
        provider = p
        ModelProviderStore.update(p)
        ModelRoles.sync()
        ModelProviderStore.notify()
        keyEditing = false
        if feedback?.tone == .failure { feedback = nil }
        justSaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { justSaved = false }
    }

    private func revert() {
        provider = saved
        apiKey = savedKey
        keyEditing = false
        feedback = nil
        fetchFeedback = nil
    }

    private func invalidateTest() {
        feedback = nil
        fetchFeedback = nil
        if provider.lastTestOK != nil { provider.lastTestOK = nil }
    }

    private func toggleModel(_ m: String) {
        if let i = provider.enabled.firstIndex(of: m) { provider.enabled.remove(at: i) }
        else { provider.enabled.append(m) }
    }

    /// 全选/取消全选只作用于当前列出的行；用途在用的模型保持勾选。
    private func setAll(_ on: Bool, in rows: [ModelCheckList.Row]) {
        let free = rows.filter { $0.lockedBy == nil }.map(\.id)
        if on {
            let have = Set(provider.enabled)
            provider.enabled.append(contentsOf: free.filter { !have.contains($0) })
        } else {
            let drop = Set(free)
            provider.enabled.removeAll { drop.contains($0) }
        }
    }

    private func addManualModel() {
        let m = (manualModel ?? "").trimmingCharacters(in: .whitespaces)
        guard !m.isEmpty else { return }
        if !provider.models.contains(m) { provider.models.append(m) }
        if !provider.enabled.contains(m) { provider.enabled.append(m) }
        manualModel = nil
    }

    /// 在途的测试或拉取只对发起时的地址、协议和 Key 有效，期间改过就丢弃结果。
    private func stillCurrent(_ started: ModelProvider, key: String) -> Bool {
        provider.id == started.id && provider.baseURL == started.baseURL
            && provider.wireApi == started.wireApi && trimmedKey == key
    }

    /// 结果落到工作副本后：发起时配置没有改动（测的就是已保存的那份），直接存下；
    /// 有改动就留在工作副本里，跟着「保存」一起写。
    private func landResult(wasClean: Bool) {
        guard wasClean else { return }
        ModelProviderStore.update(provider)
    }

    /// 有未保存修改时，结论后面补一句要点「保存」才生效。
    private var pendingSuffix: String { isDirty ? "点「保存」后生效。" : "" }

    private func fetchModels() {
        fetching = true
        fetchFeedback = nil
        let started = provider, key = trimmedKey, wasClean = !isDirty
        let wire = provider.wireApi == ModelProvider.autoWire ? "responses" : provider.wireApi
        let base = ModelProvider.trimmedBase(provider.baseURL)
        Task {
            do {
                let list = try await ModelFetcher.fetch(baseURL: base, apiKey: key, wireApi: wire)
                await MainActor.run {
                    fetching = false
                    guard stillCurrent(started, key: key) else { return }
                    let fresh = list.filter { !provider.models.contains($0) }.count
                    merge(list)
                    landResult(wasClean: wasClean)
                    let head = list.isEmpty
                        ? "服务没有返回任何模型，可以手动添加。"
                        : "已获取 \(list.count) 个模型" + (fresh > 0 && fresh < list.count ? "，其中 \(fresh) 个是新的。" : "。")
                    fetchFeedback = Feedback(tone: list.isEmpty ? .failure : .success,
                                             text: head + (list.isEmpty ? "" : pendingSuffix))
                    if testModel.isEmpty { testModel = testOptions.first ?? "" }
                }
            } catch {
                await MainActor.run {
                    fetching = false
                    guard stillCurrent(started, key: key) else { return }
                    fetchFeedback = Feedback(tone: .failure, text: "获取失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 合并新拉到的列表：勾过但这次没返回的留着；用户从没取消过勾选时新模型也勾上。
    private func merge(_ fetched: [String]) {
        let untouched = provider.models.isEmpty || Set(provider.enabled) == Set(provider.models)
        let kept = provider.enabledModels.filter { !fetched.contains($0) }
        provider.models = fetched + kept
        provider.enabled = untouched ? provider.models : provider.enabled.filter(provider.models.contains)
    }

    /// 用「测试模型」里填的模型调用一次。期间改了地址、协议、Key 或测试模型,结论丢掉。
    private func runTest() {
        let model = testModel.trimmingCharacters(in: .whitespaces)
        guard !model.isEmpty else { return }
        testing = true
        feedback = nil
        var snapshot = provider
        snapshot.baseURL = ModelProvider.trimmedBase(snapshot.baseURL)
        let key = trimmedKey, started = provider, wasClean = !isDirty
        Task {
            let r = await ProviderTester.probe(snapshot, apiKey: key, models: [model])
            await MainActor.run {
                testing = false
                guard stillCurrent(started, key: key), testModel.trimmingCharacters(in: .whitespaces) == model else { return }
                // 测的是这家列表里的模型,才把结论记成这家的连通状态(列表行的圆点)、写回探出的协议;
                // 手填的列表外模型名(可能打错)只给结论,不动保存的状态
                if provider.models.contains(model) {
                    if let w = r.wireApi, w != provider.wireApi {
                        keepTestResult = true
                        provider.wireApi = w
                    }
                    if r.testedAnthropic { provider.anthropicBeta = r.anthropicBeta }
                    provider.lastTestOK = r.outcome.ok
                    landResult(wasClean: wasClean)
                }
                // 测试器的结论已是完整的句子(「测试通过，…能连通。」「Responses 不通：…」),不再加前缀
                let detail = r.outcome.detail.trimmingCharacters(in: .whitespacesAndNewlines)
                if r.outcome.ok {
                    let sentence = detail.hasSuffix("。") || detail.isEmpty ? detail : detail + "。"
                    feedback = Feedback(tone: .success, text: sentence + pendingSuffix)
                } else {
                    feedback = Feedback(tone: .failure, text: detail)
                }
            }
        }
    }
}

/// 一行结论：转圈/对勾/叹号 + 文字。失败时红字，可选中复制。
struct FeedbackLine: View {
    let feedback: ProviderEditor.Feedback

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Group {
                switch feedback.tone {
                case .progress:
                    ProgressView().controlSize(.mini)
                        .alignmentGuide(.firstTextBaseline) { $0.height - 3 }
                case .success:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failure:
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
            }
            .frame(width: 14)
            Text(feedback.text)
                .foregroundStyle(feedback.tone == .failure ? Color.red : .secondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(.callout)
        .transition(.opacity)
    }
}

/// 模型勾选列表。行用纯 SwiftUI 图形画勾选框、一次建好不懒加载，输入不变时整块跳过重算。
struct ModelCheckList: View, Equatable {
    struct Row: Equatable, Identifiable {
        let id: String
        let on: Bool
        /// 在用这个模型的用途名；非空时勾选锁住
        let lockedBy: String?
        let wire: String
    }

    let rows: [Row]
    let onToggle: (String) -> Void

    static func == (a: Self, b: Self) -> Bool { a.rows == b.rows }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    ModelCheckRow(row: row, onToggle: onToggle).equatable()
                }
            }
        }
        .frame(height: min(CGFloat(max(rows.count, 1)) * ModelCheckRow.height, 240))
    }
}

private struct ModelCheckRow: View, Equatable {
    static let height: CGFloat = 30
    let row: ModelCheckList.Row
    let onToggle: (String) -> Void

    static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    var body: some View {
        let checked = row.on || row.lockedBy != nil
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .fill(checked ? Color.accentColor : Color.clear)
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.secondary.opacity(checked ? 0 : 0.6), lineWidth: 1)
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .opacity(checked ? 1 : 0)
            }
            .frame(width: 14, height: 14)
            .opacity(row.lockedBy == nil ? 1 : 0.45)
            Text(row.id).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(row.lockedBy.map { "\($0)在用" } ?? "")
                .font(.caption).foregroundStyle(.secondary)
            ProviderChip(text: WireRouting.label(row.wire))
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5).padding(.leading, 33)
        }
        .contentShape(Rectangle())
        .onTapGesture { if row.lockedBy == nil { onToggle(row.id) } }
    }
}
