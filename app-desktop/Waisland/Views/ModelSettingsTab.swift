import SwiftUI
import AppKit

// MARK: - 设置 ▸ 模型
//
// 上面按用途选模型（对话、后台摘要、蒸馏），下面是模型提供商列表，每家配一次地址、协议、Key
// 和模型清单；其后是联网搜索与 Embedding 服务配置。

// 本页不持有 IslandViewModel：观察整个 vm 会让流式回复期间每个 token 都重建整棵设置树。
struct ModelSettingsTab: View {
    /// 离屏快照用：直接显示「已添加」提示
    static var previewNotice: ProviderAddedNotice?
    private static let topID = "model-page-top"

    /// 刚添加的提供商：顶上显示提示，列表里那一行标「已添加」
    @State private var added: ProviderAddedNotice?

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                if let added {
                    Section {
                        AddedBanner(notice: added) { self.added = nil }
                            .id(Self.topID)
                    }
                    .listRowBackground(Color.green.opacity(0.13))
                }

                ModelRolesSection()

                ModelProvidersSection(added: $added)

                WebSearchSection()

                EmbeddingSection()
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .onAppear { if let notice = Self.previewNotice { added = notice } }
            // 添加完向导收起，页面回到顶部看提示
            .onChange(of: added) { _, notice in
                guard notice != nil else { return }
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(Self.topID, anchor: .top) }
                }
            }
        }
    }

    private struct AddedBanner: View {
        let notice: ProviderAddedNotice
        let onClose: () -> Void

        var body: some View {
            HStack(spacing: 9) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.green)
                Text("已添加 \(notice.name)，勾选了 \(notice.modelCount) 个模型。")
                Spacer(minLength: 8)
                HoverIconButton(symbol: "xmark", action: onClose)
                    .accessibilityLabel("关闭提示")
            }
        }
    }

    // MARK: Embedding(个人向量库)

    /// llama-server + GGUF 的检测/一键安装/启动停止。状态由 EmbeddingService 驱动;
    /// 服务在线后 pipeline 的向量检索自动启用(端点写入 ~/.wai/evolve/config.json)。
    private struct EmbeddingSection: View {
        @ObservedObject private var svc = EmbeddingService.shared
        // 草稿:开关 / 来源 / 远程 Provider / 自启 —— 只有点「保存」才落库并切换,避免误触切换。
        @State private var dEnabled = true
        @State private var dMode = "local"
        @State private var dURL = ""
        @State private var dKey = ""        // 走钥匙串(非明文 plist)
        @State private var keyEditing = false
        @State private var dModel = ""
        @State private var dAutoStart = true
        // 上次保存值的快照,用来判「有未保存改动」(决定保存按钮可点 + 「未保存」提示)。
        @State private var sEnabled = true
        @State private var sMode = "local"
        @State private var sURL = ""
        @State private var sKey = ""
        @State private var sModel = ""
        @State private var sAutoStart = true
        @State private var savedFlash = false
        @State private var testing = false
        /// 测试或获取模型的结论,显示在右下角按钮左边
        @State private var testOutcome: EmbeddingService.ProbeResult?
        @State private var fetching = false
        /// 「获取模型」拉到的列表;有了它模型框就变成能自己输入的下拉
        @State private var fetchedModels: [String] = []

        private var dirty: Bool {
            dEnabled != sEnabled || dMode != sMode || dURL != sURL
            || dKey != sKey || dModel != sModel || dAutoStart != sAutoStart
        }

        var body: some View {
            Section {
                Toggle("启用 embedding", isOn: $dEnabled)
                if dEnabled {
                    SettingRow {
                        SlidingSegments(items: [("local", "本机"), ("remote", "远程服务")], selection: $dMode)
                    } label: {
                        Text("来源")
                    }
                    if dMode == "local" {
                        localBody
                    } else {
                        remoteBody
                    }
                }
            } header: {
                Text("Embedding(个人向量库)")
            } footer: {
                // 用途一句话(左);右下角依次是结论、「未保存」、测试(远程时)、保存。
                // 改动只有点保存才切换/生效。
                HStack(alignment: .center, spacing: 10) {
                    Text("驱动「学到的关于我」的模糊检索。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    if remote, let o = testOutcome {
                        HStack(spacing: 5) {
                            Image(systemName: o.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(o.ok ? Color.green : Color.red)
                            Text(o.detail)
                                .foregroundStyle(o.ok ? Color.secondary : Color.red)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                        .font(.callout)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                    }
                    if dirty && !savedFlash {
                        Text("未保存").font(.caption).foregroundStyle(.orange)
                    }
                    if remote {
                        Button(action: testRemote) {
                            HStack(spacing: 5) {
                                if testing { ProgressView().controlSize(.mini) }
                                Text(testing ? "测试中" : "测试")
                            }
                        }
                        .controlSize(.small).disabled(testing || fetching)
                    }
                    Button(savedFlash ? "已保存 ✓" : "保存") { save() }
                        .controlSize(.small).disabled(savedFlash || !dirty)
                }
                .padding(.top, 4)
                .animation(.easeOut(duration: 0.18), value: testOutcome)
            }
            .listRowBackground(Color.settingsCard)
            .onAppear { svc.refresh(); loadDrafts() }
            .onChange(of: dURL) { testOutcome = nil; fetchedModels = [] }
            .onChange(of: dKey) { testOutcome = nil; fetchedModels = [] }
            .onChange(of: dModel) { if !fetching { testOutcome = nil } }
            .onChange(of: dMode) { testOutcome = nil }
        }

        private var remote: Bool { dEnabled && dMode == "remote" }

        // 本地:保留原有显示(二进制 / 模型文件 / 服务启停 / 自启)。
        @ViewBuilder private var localBody: some View {
            // llama-server 二进制
            HStack {
                Text("llama-server")
                Spacer()
                if let bin = svc.binaryPath {
                    Text(bin).font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green.opacity(0.9)).font(.system(size: 12))
                } else if svc.installing {
                    ProgressView().controlSize(.small)
                    Text("安装中…").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("未安装").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button("一键安装") { svc.install() }.controlSize(.small)
                }
            }
            // 模型文件
            HStack {
                Text("模型文件")
                Spacer()
                if let model = svc.modelPath {
                    Text((model as NSString).lastPathComponent)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .waiTooltip(model)
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green.opacity(0.9)).font(.system(size: 12))
                } else {
                    Text("未找到(扫描 ~/Downloads)").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Button("选择…") { pickModel() }.controlSize(.small)
            }
            // 服务状态 + 启停
            HStack {
                Text("服务")
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(svc.runState.label + "(端口 \(svc.port))")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                if svc.runState == .online {
                    Button("停止") { svc.stop() }.controlSize(.small)
                } else if svc.runState == .starting {
                    ProgressView().controlSize(.small)
                } else if svc.runState == .stopped {
                    Button("启动") { svc.start() }.controlSize(.small)
                        .disabled(svc.binaryPath == nil || svc.modelPath == nil)
                }
            }
            Toggle("随 WAI 自动启动", isOn: $dAutoStart)
            if let err = svc.lastError {
                Text(err).font(.caption).foregroundStyle(.red)
            }
        }

        // 远程 Provider:/v1/embeddings —— Base URL + Key + 模型。模型可以直接填;点「获取模型」拉到列表后,
        // 模型框变成能自己输入的下拉(右边的上下箭头点开挑)。测试按钮在右下角保存旁边。
        @ViewBuilder private var remoteBody: some View {
            InlineField("Base URL", text: $dURL, prompt: "https://api.openai.com/v1", error: FieldCheck.url(dURL))
            SecretField("API Key", text: $dKey, editing: $keyEditing)
            InlineField("模型", text: $dModel, prompt: "输入模型名，或先获取", suggestions: modelSuggestions) {
                Button(action: fetchModels) {
                    HStack(spacing: 5) {
                        if fetching { ProgressView().controlSize(.mini) }
                        Text(fetching ? "获取中" : fetchedModels.isEmpty ? "获取模型" : "重新获取")
                    }
                }
                .controlSize(.small)
                .disabled(fetching || testing || dURL.trimmingCharacters(in: .whitespaces).isEmpty)
                .waiTooltip("从服务拉取模型列表")
            }
        }

        // MARK: 草稿读写

        private func loadDrafts() {
            let d = UserDefaults.standard
            dEnabled = d.bool(forKey: SettingsKeys.embedEnabled); sEnabled = dEnabled
            dMode = d.string(forKey: SettingsKeys.embedMode) ?? "local"; sMode = dMode
            dURL = d.string(forKey: SettingsKeys.embedRemoteURL) ?? ""; sURL = dURL
            dModel = d.string(forKey: SettingsKeys.embedRemoteModel) ?? ""; sModel = dModel
            dAutoStart = d.bool(forKey: SettingsKeys.embedAutoStart); sAutoStart = dAutoStart
            dKey = ProviderSecret.embedApiKey() ?? ""; sKey = dKey
        }

        /// 提交草稿 → 落库(UserDefaults + 钥匙串)→ 应用(停/起本地服务 + 写 config.json)。
        private func save() {
            let d = UserDefaults.standard
            d.set(dEnabled, forKey: SettingsKeys.embedEnabled)
            d.set(dMode, forKey: SettingsKeys.embedMode)
            d.set(dURL, forKey: SettingsKeys.embedRemoteURL)
            d.set(dModel, forKey: SettingsKeys.embedRemoteModel)
            d.set(dAutoStart, forKey: SettingsKeys.embedAutoStart)
            ProviderSecret.setEmbedApiKey(dKey)
            svc.applyEmbeddingConfig()
            sEnabled = dEnabled; sMode = dMode; sURL = dURL
            sModel = dModel; sAutoStart = dAutoStart; sKey = dKey
            keyEditing = false
            savedFlash = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { savedFlash = false }
            }
        }

        /// 拉模型列表。拉到后模型框变成下拉,不自动弹出;结论写在右下角。
        private func fetchModels() {
            fetching = true
            testOutcome = nil
            let base = dURL, key = dKey
            Task {
                do {
                    let list = try await ModelFetcher.fetch(baseURL: base, apiKey: key)
                    await MainActor.run {
                        fetching = false
                        guard dURL == base, dKey == key else { return }
                        fetchedModels = list
                        testOutcome = list.isEmpty
                            ? .init(ok: false, detail: "服务没有返回任何模型，可以直接填模型名。")
                            : .init(ok: true, detail: "已获取 \(list.count) 个模型，点模型框右边的箭头挑选。")
                    }
                } catch {
                    await MainActor.run {
                        fetching = false
                        testOutcome = .init(ok: false, detail: "获取失败：\(error.localizedDescription)")
                    }
                }
            }
        }

        static func looksLikeEmbedding(_ id: String) -> Bool {
            let n = id.lowercased()
            return ["embed", "bge", "e5-", "gte", "m3e", "jina", "nomic", "rerank"].contains { n.contains($0) }
        }

        /// 名字像向量模型的排在前面
        private var modelSuggestions: [FieldSuggestions] {
            let embed = fetchedModels.filter(Self.looksLikeEmbedding)
            let rest = fetchedModels.filter { !Self.looksLikeEmbedding($0) }
            return [FieldSuggestions(title: embed.isEmpty ? nil : "向量模型", items: embed),
                    FieldSuggestions(title: embed.isEmpty ? nil : "其他模型", items: rest)]
        }

        private func testRemote() {
            testing = true; testOutcome = nil
            let base = dURL, key = dKey, model = dModel
            Task {
                let r = await svc.testRemote(baseURL: base, apiKey: key, model: model)
                await MainActor.run { testing = false; testOutcome = r }
            }
        }

        private var statusColor: Color {
            switch svc.runState {
            case .online, .onlineExternal, .onlineRemote: return .green
            case .starting:                return .orange
            case .stopped:                 return .secondary.opacity(0.4)
            }
        }

        private func pickModel() {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = []   // .gguf 没有注册 UTType,放开后自行校验后缀
            panel.allowsOtherFileTypes = true
            panel.canChooseDirectories = false
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads")
            if panel.runModal() == .OK, let url = panel.url,
               url.pathExtension.lowercased() == "gguf" {
                UserDefaults.standard.set(url.path, forKey: SettingsKeys.embedModelPath)
                svc.refresh()
            }
        }
    }
}
