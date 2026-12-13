import SwiftUI
import AppKit

// MARK: - 设置 ▸ 模型 ▸ 添加提供商(三步向导)
//
// 选服务 → 填地址和 Key(「下一步」只拉模型列表,拉到即进第三步)→ 挑模型并选一个模型试调,调通了才能添加。
// 拉列表的结论在改了地址、协议或 Key 后作废;试调的结论在换了试调模型后也作废。点「添加」才写进提供商列表和钥匙串。
// 设计稿见「模型页设计稿」画布的「方案三 添加提供商的每一步」。

/// 常用服务模板:点一下填好名称、地址和协议。
struct ProviderTemplate: Identifiable {
    let name: String
    let url: String
    let wire: String
    let blurb: String
    let tint: Color
    var id: String { name }

    static let common: [ProviderTemplate] = [
        .init(name: "OpenAI", url: "https://api.openai.com/v1", wire: "responses", blurb: "GPT 系列", tint: hex(0x1E9D8B)),
        .init(name: "Anthropic", url: "https://api.anthropic.com/v1", wire: "anthropic", blurb: "Claude 系列", tint: hex(0xC46A3A)),
        .init(name: "Gemini", url: "https://generativelanguage.googleapis.com/v1beta/openai", wire: "chat",
              blurb: "Google 的模型", tint: hex(0x307FE2)),
        .init(name: "DeepSeek", url: "https://api.deepseek.com/anthropic/v1", wire: "anthropic", blurb: "DeepSeek 系列", tint: hex(0x3557C8)),
        .init(name: "OpenRouter", url: "https://openrouter.ai/api/v1", wire: "responses", blurb: "一个 Key 用多家的模型", tint: hex(0x5E7387)),
        .init(name: "Ollama", url: "http://localhost:11434/v1", wire: "chat", blurb: "本机运行，不用 Key", tint: hex(0x319B42)),
    ]
    static let custom = ProviderTemplate(name: "自定义", url: "", wire: ModelProvider.autoWire,
                                         blurb: "自己填地址，比如公司网关或中转站", tint: Color.white.opacity(0.14))

    private static func hex(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// 刚添加的那一家:模型页顶上的提示和列表里的「已添加」都看它
struct ProviderAddedNotice: Equatable {
    let id: UUID
    let name: String
    let modelCount: Int
}

struct AddProviderWizard: View {
    enum Step: Int { case service, connect, models }

    /// 第二步拉模型列表的进度
    enum Fetch: Equatable {
        case idle
        case fetching
        case done
        case failed(CheckFailure)
    }

    /// 第三步用选定的模型试调一次的结论
    enum Check: Equatable {
        case idle
        case checking
        case passed(String)
        case failed(CheckFailure)
    }

    /// 连不上时:一句原因、一句怎么办、原始报错,以及该标红的那一栏
    struct CheckFailure: Equatable {
        enum Field { case url, key, none }
        let headline: String
        let advice: String
        let raw: String
        let field: Field
    }

    /// 离屏快照用:直接停在某一步、某个结论,不发任何请求。
    struct Preview {
        var step: Step
        var template = "DeepSeek"
        var apiKey = ""
        var fetch: Fetch = .idle
        var check: Check = .idle
        var models: [String] = []
        var unchecked: [String] = []
    }
    static var preview: Preview?

    let onCancel: () -> Void
    /// 返回 false 表示 Key 没能存进钥匙串,向导留着
    let onAdd: (ModelProvider, String) -> Bool

    @State private var step: Step = .service
    @State private var template: ProviderTemplate?
    /// 填进表单的是哪个模板;回到第一步换了模板才覆盖表单
    @State private var appliedTemplate: String?
    @State private var draft = ModelProvider(name: "", baseURL: "", wireApi: ModelProvider.autoWire)
    @State private var apiKey = ""
    @State private var fetch: Fetch = .idle
    /// 模型列表是按哪一组地址、协议和 Key 拿的;和现在填的不一样就要重新拿
    @State private var fetchFor: Signature?
    /// 第三步试调用的模型
    @State private var testModel = ""
    @State private var check: Check = .idle
    /// 结论属于哪一组地址、协议、Key 和试调模型;有一样变了,结论就作废
    @State private var checkedFor: CheckKey?
    @State private var search = ""
    @State private var manualModel: String?
    @State private var addError: String?

    private struct Signature: Equatable {
        let url: String
        let wire: String
        let key: String
    }

    private struct CheckKey: Equatable {
        let signature: Signature
        let model: String
    }

    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var signature: Signature {
        Signature(url: ModelProvider.trimmedBase(draft.baseURL), wire: draft.wireApi, key: trimmedKey)
    }
    private var hasURL: Bool { !draft.baseURL.trimmingCharacters(in: .whitespaces).isEmpty }
    /// 改过地址、协议或 Key 之后,上一次拿模型列表的结论不再算数
    private var currentFetch: Fetch { fetchFor == signature ? fetch : .idle }
    private var fetchFailure: CheckFailure? { if case .failed(let f) = currentFetch { return f } else { return nil } }
    /// 改过试调模型(或回上一步改了地址、协议、Key)之后,上一次试调的结论不再算数
    private var current: Check { checkedFor == CheckKey(signature: signature, model: testModel) ? check : .idle }
    private var passed: Bool { if case .passed = current { return true } else { return false } }
    /// 能拿来试调的模型:勾选了的里面能对话的(向量、语音、绘图这类避开)
    private var testOptions: [String] { Self.testCandidates(draft.enabledModels) }
    private var displayName: String {
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? (draft.host.isEmpty ? "提供商" : draft.host) : name
    }

    var body: some View {
        Section {
            StepIndicator(items: stepItems)
                .onAppear(perform: applyPreview)
            switch step {
            case .service: serviceRow
            case .connect: connectRows
            case .models:
                modelsRow
                checkRows
            }
            footerRow
        } header: {
            HStack {
                Text("添加提供商")
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .regular))
            }
        }
        .listRowBackground(Color.settingsCard)
        // 试调模型被取消勾选了,换成还勾着的第一个
        .onChange(of: testOptions) { _, options in
            if !options.contains(testModel) { testModel = options.first ?? "" }
        }
    }

    // MARK: 步骤条

    private var stepItems: [StepIndicator.Item] {
        let first = StepIndicator.Item(
            title: "选择服务",
            detail: step == .service ? "常用服务或自定义" : (template?.name ?? ""),
            state: step == .service ? .active : .done)
        let second: StepIndicator.Item
        switch step {
        case .service:
            second = .init(title: "地址与 Key", detail: "拿到模型列表", state: .pending)
        case .connect:
            switch currentFetch {
            case .idle, .done: second = .init(title: "地址与 Key", detail: "拿到模型列表", state: .active)
            case .fetching:    second = .init(title: "地址与 Key", detail: "正在获取模型", state: .active)
            case .failed:      second = .init(title: "地址与 Key", detail: "没连上", state: .failed)
            }
        case .models:
            second = .init(title: "地址与 Key", detail: "拿到 \(draft.models.count) 个模型", state: .done)
        }
        let third: StepIndicator.Item
        if step == .models {
            switch current {
            case .idle:     third = .init(title: "挑选模型", detail: "勾选并试调", state: .active)
            case .checking: third = .init(title: "挑选模型", detail: "正在试调", state: .active)
            case .failed:   third = .init(title: "挑选模型", detail: "没调通", state: .failed)
            case .passed:   third = .init(title: "挑选模型", detail: "已调通", state: .passedActive)
            }
        } else {
            third = .init(title: "挑选模型", detail: "勾选并试调", state: .pending)
        }
        return [first, second, third]
    }

    // MARK: 第一步

    private var serviceRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选一个服务，名称、地址和协议会自动填好。")
                .font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(ProviderTemplate.common) { t in
                    ServiceCard(template: t, selected: template?.id == t.id) { template = t }
                }
            }
            ServiceCard(template: .custom, selected: template?.id == ProviderTemplate.custom.id, dashed: true) {
                template = .custom
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: 第二步

    @ViewBuilder private var connectRows: some View {
        FieldRow(label: "名称") {
            BoxField(text: $draft.name, prompt: draft.host.isEmpty ? "例如 cpa" : draft.host)
        }
        FieldRow(label: "地址", invalid: fetchFailure?.field == .url) {
            BoxField(text: $draft.baseURL, prompt: "https://api.example.com/v1", invalid: fetchFailure?.field == .url)
        }
        FieldRow(label: "API Key", invalid: fetchFailure?.field == .key) {
            HStack(spacing: 8) {
                BoxSecretField(text: $apiKey, invalid: fetchFailure?.field == .key)
                Button("粘贴", action: pasteKey)
                    .controlSize(.small)
            }
        }
        FieldRow(label: "协议") {
            SlidingSegments(items: WireRouting.segments,
                            selection: $draft.wireApi)
            Spacer(minLength: 0)
        }
        fetchStatus
    }

    /// 第二步只拉模型列表;试调要有选定的模型,放在第三步
    @ViewBuilder private var fetchStatus: some View {
        Group {
            switch currentFetch {
            case .idle, .done:
                Text(hasURL ? "点「下一步」拉取模型列表，在下一步挑好模型再试调。" : "先填地址和 Key。")
                    .font(.callout).foregroundStyle(.secondary)
            case .fetching:
                StatusPanel(tint: Color.primary.opacity(0.07)) {
                    ProgressView().controlSize(.small)
                    Text("正在连接 \(draft.host)，拉取模型列表…").foregroundStyle(.secondary)
                }
            case .failed(let f):
                failurePanel(f)
            }
        }
        .padding(.vertical, 4)
        .animation(.easeOut(duration: 0.15), value: currentFetch)
    }

    private func failurePanel(_ f: CheckFailure) -> some View {
        StatusPanel(tint: Color.red.opacity(0.13)) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 3) {
                Text(f.headline).fontWeight(.medium).foregroundStyle(Color(red: 1, green: 0.61, blue: 0.58))
                Text(f.advice).foregroundStyle(.secondary)
                if !f.raw.isEmpty {
                    Text(f.raw)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 第三步

    private var modelsRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("拿到 \(draft.models.count) 个模型，默认全选。")
                .font(.callout).foregroundStyle(.secondary)
            modelList
        }
        .padding(.vertical, 6)
    }

    /// 选一个勾选了的模型试调,调通了才能添加
    @ViewBuilder private var checkRows: some View {
        FieldRow(label: "试调") {
            if testOptions.isEmpty {
                Text("先勾选一个能对话的模型。").font(.callout).foregroundStyle(.secondary)
            } else {
                DropdownPicker(selection: $testModel, options: testOptions.map { ($0, $0) })
                    .fixedSize()
                Group {
                    switch current {
                    case .idle:
                        Button("检查连接", action: runCheck).buttonStyle(.borderedProminent)
                    case .failed:
                        Button("重新检查", action: runCheck).buttonStyle(.borderedProminent)
                    case .checking:
                        Button("检查连接", action: {}).disabled(true)
                    case .passed:
                        Button("重新检查", action: runCheck)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        checkStatus
    }

    @ViewBuilder private var checkStatus: some View {
        Group {
            switch current {
            case .idle:
                Text("用选中的模型调用一次，调通了才能添加。")
                    .font(.callout).foregroundStyle(.secondary)
            case .checking:
                StatusPanel(tint: Color.primary.opacity(0.07)) {
                    ProgressView().controlSize(.small)
                    Text("正在用 \(testModel) 试调…").foregroundStyle(.secondary)
                }
            case .failed(let f):
                failurePanel(f)
            case .passed(let summary):
                StatusPanel(tint: Color.green.opacity(0.13)) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(summary).foregroundStyle(Color(red: 0.56, green: 0.9, blue: 0.67))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 4)
        .animation(.easeOut(duration: 0.15), value: current)
    }

    private var modelList: some View {
        let filtered = search.isEmpty ? draft.models : draft.models.filter { $0.localizedCaseInsensitiveContains(search) }
        let on = Set(draft.enabled)
        let rows = filtered.map {
            ModelCheckList.Row(id: $0, on: on.contains($0), lockedBy: nil, wire: draft.resolvedWire(for: $0))
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                SearchField(text: $search, prompt: "搜索模型", count: search.isEmpty ? nil : rows.count)
                Button("全选") { setAll(true, rows) }.disabled(!rows.contains { !$0.on })
                Button("取消全选") { setAll(false, rows) }.disabled(!rows.contains(where: \.on))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .padding(8)
            Divider()
            ModelCheckList(rows: rows, onToggle: toggleModel).equatable()
            Divider()
            manualRow
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.settingsCard))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    @ViewBuilder private var manualRow: some View {
        if let manualModel {
            HStack(spacing: 8) {
                BoxField(text: Binding(get: { manualModel }, set: { self.manualModel = $0 }),
                         prompt: "模型名，例如 deepseek-v4", onSubmit: addManualModel)
                Button("添加", action: addManualModel)
                    .disabled(manualModel.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("取消") { self.manualModel = nil }
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        } else {
            Button { manualModel = "" } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).frame(width: 14)
                    Text("手动添加模型名…")
                    Spacer()
                }
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: 32)
        }
    }

    // MARK: 底部

    private var footerRow: some View {
        HStack(spacing: 10) {
            switch step {
            case .service:
                Text(template.map { "已选 \($0.name)" } ?? "还没选服务")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("下一步：填写地址和 Key", action: goToConnect)
                    .buttonStyle(.borderedProminent)
                    .disabled(template == nil)
            case .connect:
                Button("上一步") { step = .service }
                Spacer()
                Button(currentFetch == .fetching ? "正在获取模型…" : "下一步：挑选模型", action: runFetch)
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasURL || currentFetch == .fetching)
            case .models:
                Button("上一步") { step = .connect }
                Spacer()
                if let addError {
                    Text(addError).font(.callout).foregroundStyle(.red).lineLimit(2)
                }
                Text(passed ? "已勾选 \(draft.enabledModels.count) 个" : "试调通过后才能添加")
                    .font(.callout).foregroundStyle(.secondary)
                Button("添加 \(displayName)", action: add)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.enabledModels.isEmpty || !passed)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: 动作

    private func goToConnect() {
        guard let template else { return }
        if appliedTemplate != template.id {
            draft.name = template.url.isEmpty ? "" : template.name
            draft.baseURL = template.url
            draft.wireApi = template.wire
            draft.models = []
            draft.enabled = []
            appliedTemplate = template.id
        }
        step = .connect
    }

    private func pasteKey() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        apiKey = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func toggleModel(_ m: String) {
        if let i = draft.enabled.firstIndex(of: m) { draft.enabled.remove(at: i) } else { draft.enabled.append(m) }
    }

    /// 全选、取消全选只作用于当前列出的行
    private func setAll(_ on: Bool, _ rows: [ModelCheckList.Row]) {
        let ids = rows.map(\.id)
        if on {
            let have = Set(draft.enabled)
            draft.enabled.append(contentsOf: ids.filter { !have.contains($0) })
        } else {
            let drop = Set(ids)
            draft.enabled.removeAll { drop.contains($0) }
        }
    }

    private func addManualModel() {
        let m = (manualModel ?? "").trimmingCharacters(in: .whitespaces)
        guard !m.isEmpty else { return }
        if !draft.models.contains(m) { draft.models.append(m) }
        if !draft.enabled.contains(m) { draft.enabled.append(m) }
        manualModel = nil
    }

    private func add() {
        var p = draft
        p.name = displayName
        p.baseURL = ModelProvider.trimmedBase(p.baseURL)
        p.lastTestOK = true
        addError = onAdd(p, trimmedKey) ? nil : "Key 没能存进钥匙串。若弹出钥匙串授权框请点「允许」，再点一次「添加」。"
    }

    /// 第二步的「下一步」:拉模型列表,拿到了就进第三步(默认全选)。
    /// 地址、协议、Key 没改过、列表已经拿到,直接进去,不重拉、不冲掉勾选。期间改了任何一样,回来的结果丢掉。
    private func runFetch() {
        if currentFetch == .done, !draft.models.isEmpty { enterModels(); return }
        var p = draft
        p.baseURL = ModelProvider.trimmedBase(p.baseURL)
        let key = trimmedKey, sig = signature
        fetch = .fetching
        fetchFor = sig
        let fetchWire = p.wireApi == ModelProvider.autoWire ? "responses" : p.wireApi
        Task {
            let result: Result<[String], Error>
            do {
                result = .success(try await ModelFetcher.fetch(baseURL: p.baseURL, apiKey: key, wireApi: fetchWire))
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                guard fetchFor == sig, signature == sig, step == .connect else { return }
                switch result {
                case .success(let models):
                    draft.models = models
                    draft.enabled = models
                    fetch = .done
                    check = .idle
                    checkedFor = nil
                    enterModels()
                case .failure(let error):
                    fetch = .failed(CheckFailure.from(error))
                }
            }
        }
    }

    private func enterModels() {
        if !testOptions.contains(testModel) { testModel = testOptions.first ?? "" }
        step = .models
    }

    /// 用选定的模型试调一次。期间换了试调模型,回来的结论直接丢掉。
    private func runCheck() {
        let model = testModel
        guard !model.isEmpty else { return }
        var p = draft
        p.baseURL = ModelProvider.trimmedBase(p.baseURL)
        let key = trimmedKey, k = CheckKey(signature: signature, model: model)
        check = .checking
        checkedFor = k
        let started = Date()
        Task {
            let probe = await ProviderTester.probe(p, apiKey: key, models: [model])
            await MainActor.run {
                guard checkedFor == k else { return }
                // 试调途中换了模型或改了配置:这次结论丢掉,也别把「正在试调」留着(切回原模型会一直转圈)
                guard CheckKey(signature: signature, model: testModel) == k else {
                    check = .idle
                    checkedFor = nil
                    return
                }
                if probe.outcome.ok {
                    let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                    check = .passed("用 \(model) 调通了，\(Self.protocolPhrase(p, probe: probe, models: [model]))，用时 \(elapsed) 秒。")
                    let listed = fetchFor == k.signature
                    if let w = probe.wireApi, w != draft.wireApi { draft.wireApi = w }
                    if probe.testedAnthropic { draft.anthropicBeta = probe.anthropicBeta }
                    // 探测改写了协议:模型列表和结论都跟着新协议走,回上一步再下一步不用重拉
                    if listed { fetchFor = signature }
                } else {
                    check = .failed(CheckFailure.fromProbe(probe.outcome.detail))
                }
                checkedFor = CheckKey(signature: signature, model: model)
            }
        }
    }

    /// 试调时避开向量、语音、绘图这类不能对话的模型,免得挑到它们误判连不上
    static func testCandidates(_ models: [String]) -> [String] {
        let skip = ["embedding", "embed", "tts", "whisper", "dall-e", "image", "nano-banana",
                    "imagen", "audio", "moderation", "realtime", "transcribe", "rerank", "search"]
        let chat = models.filter { m in
            let lower = m.lowercased()
            return !skip.contains { lower.contains($0) }
        }
        return chat.isEmpty ? models : chat
    }

    private static func protocolPhrase(_ p: ModelProvider, probe: ProviderTester.ProviderProbe, models: [String]) -> String {
        var wires: [String] = []
        if let w = probe.wireApi {
            wires = [w]
        } else if p.wireApi == ModelProvider.autoWire {
            for m in models {
                let w = p.resolvedWire(for: m)
                if !wires.contains(w) { wires.append(w) }
            }
        } else {
            wires = [p.wireApi]
        }
        let names = wires.map(WireRouting.label)
        return names.count > 1 ? "\(names.joined(separator: "、")) 协议都能用" : "\(names.first ?? "") 协议可用"
    }

    private func applyPreview() {
        guard let preview = Self.preview else { return }
        let t = (ProviderTemplate.common + [.custom]).first { $0.name == preview.template }
        template = t
        if preview.step != .service, let t {
            appliedTemplate = t.id
            draft.name = t.url.isEmpty ? "" : t.name
            draft.baseURL = t.url
            draft.wireApi = t.wire
        }
        apiKey = preview.apiKey
        draft.models = preview.models
        draft.enabled = preview.models.filter { !preview.unchecked.contains($0) }
        fetch = preview.fetch
        fetchFor = signature
        testModel = testOptions.first ?? ""
        check = preview.check
        checkedFor = CheckKey(signature: signature, model: testModel)
        step = preview.step
    }
}

extension AddProviderWizard.CheckFailure {
    /// 拉模型列表这一步出的错
    static func from(_ error: Error) -> Self {
        let raw = error.localizedDescription
        if let e = error as? ModelFetcher.FetchError {
            switch e {
            case .badURL:
                return .init(headline: "地址格式不对。", advice: "地址要以 http:// 或 https:// 开头，一般以 /v1 结尾。", raw: "", field: .url)
            case .insecure:
                return .init(headline: "为了保护 Key，远程地址必须用 https。", advice: "把地址改成 https:// 开头。", raw: "", field: .url)
            case .http(let code) where code == 401 || code == 403:
                return .init(headline: "Key 不对或已失效，服务拒绝了这次请求。", advice: "重新复制一把 Key，粘贴进来再检查。", raw: raw, field: .key)
            case .http(404):
                return .init(headline: "地址上找不到模型列表接口。", advice: "核对地址，一般以 /v1 结尾。", raw: raw, field: .url)
            case .http(429):
                return .init(headline: "请求太频繁，服务暂时拒绝了。", advice: "稍等一会儿再检查。", raw: raw, field: .none)
            case .http(let code) where code >= 500:
                return .init(headline: "服务那边出错了。", advice: "稍后再试，或者换一个地址。", raw: raw, field: .none)
            case .http:
                return .init(headline: "服务返回了错误。", advice: "核对地址和 Key 后再检查。", raw: raw, field: .none)
            case .empty:
                return .init(headline: "服务没有返回任何模型。", advice: "核对地址是不是指向模型服务。", raw: "", field: .url)
            }
        }
        if let e = error as? URLError {
            switch e.code {
            case .timedOut:
                return .init(headline: "连接超时了。", advice: "检查网络；用了代理的话，确认代理开着。", raw: raw, field: .url)
            case .cannotFindHost, .dnsLookupFailed:
                return .init(headline: "找不到这个地址。", advice: "核对地址里的域名。", raw: raw, field: .url)
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return .init(headline: "安全连接没有建立起来。", advice: "核对地址是不是 https，或者检查代理设置。", raw: raw, field: .url)
            default:
                return .init(headline: "连不上这个地址。", advice: "检查网络和地址；用了代理的话，确认代理开着。", raw: raw, field: .url)
            }
        }
        return .init(headline: "连接失败。", advice: "检查网络和地址后再试。", raw: raw, field: .none)
    }

    /// 第三步试调选定的模型没通过
    static func fromProbe(_ detail: String) -> Self {
        if detail.contains("HTTP 401") || detail.contains("HTTP 403") {
            return .init(headline: "Key 不对，或者没有开通这个模型。", advice: "回上一步换一把 Key，或者到服务后台开通模型权限。",
                         raw: detail, field: .key)
        }
        return .init(headline: "这个模型没有调通。", advice: "换一个模型试试，或者回上一步换个协议再来。",
                     raw: detail, field: .none)
    }
}

// MARK: - 小部件

/// 三步的进度:做完的打勾,当前的高亮,没连上的标红
struct StepIndicator: View {
    enum Phase { case done, active, passedActive, failed, pending }
    struct Item {
        let title: String
        let detail: String
        let state: Phase
    }
    let items: [Item]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(items.indices, id: \.self) { i in
                let item = items[i]
                let last = i == items.count - 1
                HStack(spacing: 9) {
                    badge(i + 1, item.state)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(item.state == .pending ? Color.secondary : Color.primary)
                        Text(item.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(detailColor(item.state))
                            .lineLimit(1)
                    }
                    .fixedSize()
                    if !last {
                        Rectangle()
                            .fill(item.state == .done ? Color.green.opacity(0.5) : Color.primary.opacity(0.15))
                            .frame(height: 1)
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: last ? nil : .infinity)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private func badge(_ n: Int, _ state: Phase) -> some View {
        ZStack {
            Circle().fill(fill(state))
            if state == .done {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.06, green: 0.16, blue: 0.09))
            } else {
                Text("\(n)").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(state == .pending ? Color.secondary : Color.white)
            }
        }
        .frame(width: 24, height: 24)
    }

    private func fill(_ state: Phase) -> Color {
        switch state {
        case .done: return .green
        case .active, .passedActive: return .accentColor
        case .failed: return .red
        case .pending: return Color.primary.opacity(0.12)
        }
    }

    private func detailColor(_ state: Phase) -> Color {
        switch state {
        case .failed: return Color(red: 1, green: 0.48, blue: 0.45)
        case .passedActive: return .green
        default: return .secondary
        }
    }
}

/// 第一步的服务卡片:选中描蓝边带对勾,悬停铺浅底
private struct ServiceCard: View {
    let template: ProviderTemplate
    let selected: Bool
    var dashed = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group {
                    if template.url.isEmpty {
                        Image(systemName: "plus").font(.system(size: 12, weight: .semibold))
                    } else {
                        Text(String(template.name.prefix(1))).font(.system(size: 13, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(template.tint))
                VStack(alignment: .leading, spacing: 2) {
                    Text(template.name).font(.system(size: 13, weight: .medium))
                    Text(template.blurb).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: dashed ? 48 : 58, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(hovering ? 0.07 : 0.03)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.14),
                              style: StrokeStyle(lineWidth: 1, dash: dashed && !selected ? [4, 3] : [])))
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white, Color.accentColor)
                        .padding(7)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 第二步的一行:左边固定宽的标签,右边是输入框;该标红时标签变红(输入框的红框由输入框自己画)
private let fieldLabelWidth: CGFloat = 64

private struct FieldRow<Content: View>: View {
    let label: String
    var invalid = false
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(invalid ? Color(red: 1, green: 0.48, blue: 0.45) : Color.primary)
                .frame(width: fieldLabelWidth, alignment: .leading)
            content
        }
    }
}

/// 检查结论的底板:一块浅色圆角,左边图标右边文字
private struct StatusPanel<Content: View>: View {
    let tint: Color
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            content
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint))
    }
}
