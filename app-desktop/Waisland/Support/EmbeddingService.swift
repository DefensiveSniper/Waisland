import Foundation

/// Local embedding service for the personal vector layer (docs/done/self-evolution.md §9):
/// llama-server + a GGUF embedding model (Qwen3-Embedding), managed from Settings.
/// Detection → one-click install (Homebrew) → start/stop → health probe. Everything
/// stays on this Mac; when the service comes online we write its URL into
/// `~/.wai/evolve/config.json` so the evolution pipeline (embed.py) picks it up.
@MainActor
final class EmbeddingService: ObservableObject {
    static let shared = EmbeddingService()

    enum RunState: Equatable {
        case stopped, starting, online, onlineExternal, onlineRemote
        var label: String {
            switch self {
            case .stopped:        return "未运行"
            case .starting:       return "启动中…"
            case .online:         return "在线"
            case .onlineExternal: return "在线(外部启动)"
            case .onlineRemote:   return "在线(Remote)"
            }
        }
    }

    @Published var binaryPath: String?          // llama-server, nil = 未安装
    @Published var modelPath: String?           // .gguf, nil = 未找到
    @Published var installing = false
    @Published var runState: RunState = .stopped
    @Published var lastError: String?

    private var process: Process?
    private var probeTask: Task<Void, Never>?
    /// 启动令牌:start/stop 各递增一次,收编模型期间还没有子进程可比对,靠它作废过期的启动。
    private var launchToken = 0

    var port: Int {
        let v = UserDefaults.standard.integer(forKey: SettingsKeys.embedPort)
        return v == 0 ? 8318 : v
    }

    // MARK: - Detection

    /// Re-detect binary + model + live status. Call on tab appear.
    func refresh() {
        // detectModel 会枚举 ~/Downloads(可达数千条目)并逐个候选 gguf 读文件属性,
        // 同步跑在主线程会让「模型」页切入卡一下 —— 探测放后台,结果回主线程回填。
        Task { [weak self] in
            let (bin, model) = await Task.detached(priority: .userInitiated) {
                (Self.detectBinary(), Self.detectModel())
            }.value
            guard let self else { return }
            self.binaryPath = bin
            self.modelPath = model
            let defaults = UserDefaults.standard
            let enabled = defaults.bool(forKey: SettingsKeys.embedEnabled)
            let mode = defaults.string(forKey: SettingsKeys.embedMode) ?? "local"
            guard enabled else {
                self.runState = .stopped
                return
            }
            let alive = mode == "remote"
                ? await self.probeSavedRemote()
                : await self.probeOnce()
            if alive {
                self.runState = mode == "remote"
                    ? .onlineRemote
                    : ((self.process?.isRunning == true) ? .online : .onlineExternal)
            } else if self.process?.isRunning != true, self.runState != .starting {
                self.runState = .stopped
            }
        }
    }

    nonisolated static func detectBinary() -> String? {
        for p in ["/opt/homebrew/bin/llama-server", "/usr/local/bin/llama-server"]
        where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    /// Stable model home: adopted copies live here, safe from Downloads cleanups.
    nonisolated static var modelsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/models", isDirectory: true)
    }

    /// 我们启动的 llama-server 的 PID 落盘 —— 崩溃/强退后下次启动据此精确清理孤儿。
    nonisolated static var pidFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wai/embed.pid")
    }

    /// Saved choice first; then ~/.wai/models (adopted, stable); then ~/Downloads
    /// (largest embedding GGUF wins — the user's Q8_0 beats stray smaller quants).
    nonisolated static func detectModel() -> String? {
        let saved = UserDefaults.standard.string(forKey: SettingsKeys.embedModelPath) ?? ""
        if !saved.isEmpty, FileManager.default.fileExists(atPath: saved) { return saved }
        for dir in [modelsDir.path,
                    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path] {
            if let hit = largestEmbeddingGGUF(in: dir) { return hit }
        }
        return nil
    }

    nonisolated private static func largestEmbeddingGGUF(in dir: String) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let ggufs = names.filter {
            $0.lowercased().hasSuffix(".gguf") && $0.lowercased().contains("embedding")
        }.map { (dir as NSString).appendingPathComponent($0) }
        return ggufs.max { a, b in
            let sa = (try? FileManager.default.attributesOfItem(atPath: a)[.size] as? Int) ?? 0
            let sb = (try? FileManager.default.attributesOfItem(atPath: b)[.size] as? Int) ?? 0
            return sa < sb
        }
    }

    /// 收编:把 Downloads 等易失位置的模型克隆进 ~/.wai/models(APFS `cp -c`,
    /// 同卷瞬时且不占双倍空间;跨卷回退普通拷贝)。之后引用稳定路径——
    /// 用户清理下载目录不影响服务。阻塞调用,必须在后台线程跑。
    nonisolated static func adoptBlocking(_ path: String) -> String {
        let dir = modelsDir
        if path.hasPrefix(dir.path) { return path }   // 已在稳定目录
        let dest = dir.appendingPathComponent((path as NSString).lastPathComponent)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/cp")
            p.arguments = ["-c", path, dest.path]   // APFS clonefile
            try? p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 {
                try? FileManager.default.copyItem(atPath: path, toPath: dest.path)
            }
        }
        guard FileManager.default.fileExists(atPath: dest.path) else { return path }
        UserDefaults.standard.set(dest.path, forKey: SettingsKeys.embedModelPath)
        return dest.path
    }

    // MARK: - One-click install (Homebrew)

    func install() {
        guard !installing else { return }
        guard let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            lastError = "未找到 Homebrew —— 先装 brew,或手动安装 llama.cpp"
            return
        }
        installing = true
        lastError = nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: brew)
        p.arguments = ["install", "llama.cpp"]
        // 跳过 brew 自更新:本机网络到 GitHub 慢,自更新会卡住一键安装(实测)。
        var env = ProcessInfo.processInfo.environment
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        p.environment = env
        let log = FileHandle.logFile("/tmp/wai-embed-install.log")
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self else { return }
                self.installing = false
                self.binaryPath = Self.detectBinary()
                if self.binaryPath == nil {
                    self.lastError = "安装失败(exit \(proc.terminationStatus)),日志:/tmp/wai-embed-install.log"
                }
            }
        }
        do { try p.run() } catch {
            installing = false
            lastError = "brew 启动失败:\(error.localizedDescription)"
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard process?.isRunning != true, runState != .onlineExternal else { return }
        guard let bin = binaryPath else { lastError = "llama-server 未安装"; return }
        guard let model = modelPath else { lastError = "没找到 embedding 模型(.gguf)"; return }
        lastError = nil
        runState = .starting
        launchToken &+= 1
        let token = launchToken
        // 先收编进 ~/.wai/models(APFS 克隆,瞬时),再用稳定路径起服务。
        Task { [weak self] in
            let stable = await Task.detached { Self.adoptBlocking(model) }.value
            guard let self, token == self.launchToken else { return }
            self.modelPath = stable
            self.launch(bin: bin, model: stable)
        }
    }

    private func launch(bin: String, model: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        // Qwen3-Embedding 要求 last-token pooling;-c 8192 够个人语料句段。
        p.arguments = ["-m", model, "--embedding", "--pooling", "last",
                       "-c", "8192", "--port", String(port), "--host", "127.0.0.1"]
        let log = FileHandle.logFile("/tmp/wai-embed.log")
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] terminatedProcess in
            Task { @MainActor in self?.endLaunch(terminatedProcess) }
        }
        do { try p.run() } catch {
            runState = .stopped
            lastError = "启动失败:\(error.localizedDescription)"
            return
        }
        process = p
        // 记下 PID:崩溃/强退(applicationWillTerminate 不触发)后,下次启动据此清理孤儿。
        try? String(p.processIdentifier).write(to: Self.pidFile, atomically: true, encoding: .utf8)
        // 4GB 模型加载要十几秒:轮询直到在线(90s 超时),成功后把端点写给 pipeline。
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            for _ in 0..<45 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, self.process === p else { return }
                let alive = await self.probeOnce()
                // 探测期间可能已停止或换了子进程,迟到的结果只对发起它的那个子进程生效。
                guard !Task.isCancelled, self.process === p else { return }
                if alive, p.isRunning {
                    self.runState = .online
                    self.writePipelineConfig()
                    EvolvePipelineRunner.shared.reindex()   // 本地模型就绪:向量库按它补齐或重建
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.endLaunch(p, error: "90 秒内未就绪,日志:/tmp/wai-embed.log")
        }
    }

    /// 子进程收场的唯一出口,只认当前这一个子进程。还活着就先结束它,状态等它真正退出
    /// 再回到「未运行」,免得端口仍被占着却显示可以再启动。
    private func endLaunch(_ p: Process, error: String? = nil) {
        guard process === p else { return }
        if let error { lastError = error }
        if p.isRunning {
            p.terminate()
            // 加载模型期间可能不响应 SIGTERM,宽限后强杀,保证退出回调一定会来。
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            return
        }
        process = nil
        try? FileManager.default.removeItem(at: Self.pidFile)
        if runState == .starting, lastError == nil {
            lastError = "服务退出了,日志:/tmp/wai-embed.log"
        }
        if runState != .stopped { runState = .stopped }
    }

    func stop() {
        launchToken &+= 1
        probeTask?.cancel()
        runState = .stopped
        try? FileManager.default.removeItem(at: Self.pidFile)
        guard let p = process, p.isRunning else { return }
        process = nil
        p.terminate()
    }

    /// 清掉上次崩溃/强退遗留、由我们启动的 llama-server 孤儿:按 `~/.wai/embed.pid` 精确匹配
    /// (且核对是 llama-server,防 PID 复用),只杀我们自己起的那个,不碰用户手动起的外部服务。
    func reapOrphan() {
        guard let s = try? String(contentsOf: Self.pidFile, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        if kill(pid, 0) == 0, Self.procComm(pid).contains("llama-server") {
            kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: Self.pidFile)
    }

    nonisolated private static func procComm(_ pid: Int32) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "comm=", "-p", String(pid)]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 启动时据「总开关 + 模式」决定:关 → 清端点;远程 → 把远程端点写给 pipeline;
    /// 本地 → 写本地端点,并在勾了「随 Waisland 自动启动」且组件齐备时拉起 llama-server。
    func autoStartIfEnabled() {
        let d = UserDefaults.standard
        reapOrphan()           // 先清掉上次崩溃/强退遗留的 llama-server 孤儿(即便本次关着 embedding)
        syncPipelineConfig()   // 任何情况都先把 config.json 同步成当前设置
        if d.bool(forKey: SettingsKeys.embedEnabled),
           (d.string(forKey: SettingsKeys.embedMode) ?? "local") == "remote" {
            refresh()
            return
        }
        guard d.bool(forKey: SettingsKeys.embedEnabled),
              (d.string(forKey: SettingsKeys.embedMode) ?? "local") == "local",
              d.bool(forKey: SettingsKeys.embedAutoStart) else { return }
        refresh()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            if self.runState == .stopped, self.binaryPath != nil, self.modelPath != nil {
                self.start()
            }
        }
    }

    // MARK: - Probe / pipeline config

    func probeOnce() async -> Bool {
        guard var req = URL(string: "http://127.0.0.1:\(port)/v1/embeddings")
            .map({ URLRequest(url: $0) }) else { return false }
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["input": "ping", "model": "embedding"])
        req.timeoutInterval = 3
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// 远程 embedding 端点连通性测试结果。
    struct ProbeResult: Equatable { let ok: Bool; let detail: String }

    /// 远程 OpenAI 兼容 /v1/embeddings 测试:发一条最小请求,成功回报维度。
    func testRemote(baseURL: String, apiKey: String, model: String) async -> ProbeResult {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty, let url = URL(string: "\(base)/embeddings") else {
            return ProbeResult(ok: false, detail: "Base URL 无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "input": "ping", "model": model.isEmpty ? "embedding" : model])
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let arr = obj["data"] as? [[String: Any]],
                   let vec = arr.first?["embedding"] as? [Any] {
                    return ProbeResult(ok: true, detail: "成功，向量维度 \(vec.count)")
                }
                return ProbeResult(ok: true, detail: "成功")
            }
            let body = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
            return ProbeResult(ok: false, detail: "HTTP \(code) \(body)")
        } catch {
            return ProbeResult(ok: false, detail: error.localizedDescription)
        }
    }

    /// 使用已经保存的 Remote Provider 配置探测实际可用性，作为全局状态的唯一远程来源。
    private func probeSavedRemote() async -> Bool {
        let defaults = UserDefaults.standard
        let result = await testRemote(
            baseURL: defaults.nonEmpty(SettingsKeys.embedRemoteURL) ?? "",
            apiKey: ProviderSecret.embedApiKey() ?? "",
            model: defaults.nonEmpty(SettingsKeys.embedRemoteModel) ?? ""
        )
        return result.ok
    }

    // MARK: - pipeline config (~/.wai/evolve/config.json)

    /// 把 embedding 端点写进 config.json,供自进化 pipeline(embed.py)读取。url 空 = 无端点;
    /// enabled=false 时 embed.py 直接判 offline(不管是否有外部 :8318 在跑)。
    private func writeConfig(enabled: Bool, embedURL: String, apiKey: String, model: String) {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/evolve", isDirectory: true)
        let url = root.appendingPathComponent("config.json")
        var cfg: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let old = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            cfg = old
        }
        cfg["embed_enabled"] = enabled
        cfg["embed_url"] = embedURL
        cfg["embed_api_key"] = apiKey
        cfg["embed_model"] = model
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted]) {
            try? data.write(to: url)
        }
    }

    /// 本地服务在线时写本地端点(无 Key,模型名由 llama-server 忽略)。仅当「已保存」状态确实是
    /// 启用+本地时才写 —— 草稿态(尚未点保存的切换)不让服务上线路径抢先改 config,保证「点保存才切换」。
    private func writePipelineConfig() {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.embedEnabled),
              (d.string(forKey: SettingsKeys.embedMode) ?? "local") == "local" else { return }
        writeConfig(enabled: true, embedURL: "http://127.0.0.1:\(port)/v1", apiKey: "", model: "embedding")
    }

    /// 设置页点「保存」后调用:据已保存的 开关/来源 停起本地服务,并把 config.json 同步成保存态。
    func applyEmbeddingConfig() {
        let d = UserDefaults.standard
        let enabled = d.bool(forKey: SettingsKeys.embedEnabled)
        let mode = d.string(forKey: SettingsKeys.embedMode) ?? "local"
        if !enabled || mode == "remote" { stop() }   // 关 / 远程 → 停本地服务
        syncPipelineConfig()                          // 写 config.json 为已保存状态
        if enabled, mode == "remote" {
            refresh()                                 // Remote 保存后立即按真实端点更新全局状态
        }
        // 换了端点或模型,向量库要按新模型重建;没变时 --reindex 只探一次活就结束。
        // 本地服务还没起来的,等它上线时再触发(见 launch)。
        if enabled, mode == "remote" || runState == .online || runState == .onlineExternal {
            EvolvePipelineRunner.shared.reindex()
        }
        if enabled, mode == "local", d.bool(forKey: SettingsKeys.embedAutoStart),
           runState == .stopped, binaryPath != nil, modelPath != nil {
            start()                                   // 本地 + 自启:把服务拉起来
        }
    }

    /// 据当前设置(总开关 + 模式)把 config.json 同步成正确状态。开关/模式/远程字段变更或启动时调用。
    func syncPipelineConfig() {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.embedEnabled) else {
            writeConfig(enabled: false, embedURL: "", apiKey: "", model: "")
            return
        }
        if (d.string(forKey: SettingsKeys.embedMode) ?? "local") == "remote" {
            writeConfig(enabled: true,
                        embedURL: d.nonEmpty(SettingsKeys.embedRemoteURL) ?? "",
                        apiKey: ProviderSecret.embedApiKey() ?? "",
                        model: d.nonEmpty(SettingsKeys.embedRemoteModel) ?? "")
        } else {
            writePipelineConfig()   // 本地端点(无 Key);服务未起时 pipeline 探活自然 offline
        }
    }
}

private extension FileHandle {
    /// Append-mode file handle for child-process logs (created if missing).
    static func logFile(_ path: String) -> FileHandle {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let h = FileHandle(forWritingAtPath: path) ?? .nullDevice
        h.seekToEndOfFile()
        return h
    }
}
