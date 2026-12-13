import Foundation

/// Computer-Use 视觉兜底(OmniParser)sidecar 的生命周期管理 —— 由 Waisland 拉起/健康探测,
/// 在「设置 ▸ 高级 ▸ Computer Use」里展示状态与控制。
///
/// 分工:
/// - **环境自动写入**:启动时 [`bootstrapWorkspace`] 把 `~/.wai/omniparser/` 目录与运行脚本
///   (server.py / requirements.txt,从 app bundle 拷出,随版本覆盖)写好——除了 Waisland
///   本体自带的东西,sidecar 运行所需的一切都物化在 `~/.wai/omniparser/` 下、可写、自包含。
/// - **重资产不入本体、手动获取**:Python venv(依赖)与模型(model.pt + easyocr)都不随
///   Waisland 分发;venv 由设置页「准备环境」就地安装到 `~/.wai/omniparser/.venv`,模型支持
///   **手动放进路径** 或 **按 URL 直接下载安装**([`downloadOne`]/[`downloadMissing`])。
/// - **服务由 Waisland 拉起**:据 `WAI_OMNIPARSER_URL` 内核连本服务(computer/omniparser.rs);
///   没起/连不上时内核自动回退主模型视觉。
///
/// 参照 [`EmbeddingService`] 的服务模板(检测 → 启停 → 健康探测 → 随启动自启)。
@MainActor
final class ComputerUseSidecar: ObservableObject {
    static let shared = ComputerUseSidecar()

    enum RunState: Equatable {
        case stopped, starting, online, onlineExternal, failed
        var label: String {
            switch self {
            case .stopped:        return "未运行"
            case .starting:       return "启动中…"
            case .online:         return "在线"
            case .onlineExternal: return "在线(外部启动)"
            case .failed:         return "启动失败"
            }
        }
    }

    @Published var runState: RunState = .stopped
    @Published var ocrOnline: Bool? = nil        // /health 报告的 OCR 是否可用;nil = 未知
    @Published var workspaceReady = false        // ~/.wai/omniparser 的 server.py 是否已写入
    @Published var venvPython: String? = nil     // 找到的 venv python;nil = 环境未就绪
    @Published var lastError: String? = nil
    @Published var busy = false                  // 下载/装环境进行中
    @Published var downloadingID: String? = nil  // 正在下载的模型项(逐项按钮 loading)
    @Published var activity: String = ""         // 当前后台动作的一行状态
    /// 触发 UI 重算「模型是否就位」的信号(下载/放置后 +1)。
    @Published var modelsRevision = 0

    private var process: Process?
    private var probeTask: Task<Void, Never>?

    // MARK: - 路径(一切物化在 ~/.wai/omniparser)

    nonisolated static var modelsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/omniparser", isDirectory: true)
    }
    nonisolated private static var venvDir: URL { modelsDir.appendingPathComponent(".venv", isDirectory: true) }

    /// 一个可获取的模型项:支持「手动放进 `dest`」或「按 `url` 下载(zip 自动解压)」。
    struct ModelItem: Identifiable {
        let id: String          // 展示名
        let filename: String    // 落地文件名(如 model.pt / craft_mlt_25k.pth)
        let url: String         // 直接下载地址(.pt 或含单个 .pth 的 .zip)
        let isZip: Bool
        let subdir: String?     // "easyocr" 放子目录;nil 放根
        var dest: URL {
            let base = subdir.map { ComputerUseSidecar.modelsDir.appendingPathComponent($0) }
                ?? ComputerUseSidecar.modelsDir
            return base.appendingPathComponent(filename)
        }
        var present: Bool { FileManager.default.fileExists(atPath: dest.path) }
    }

    /// 需下载的模型:**仅 YOLO 图标检测器**(文字 OCR 用 macOS Vision,系统自带、无权重)。
    static let modelItems: [ModelItem] = [
        .init(id: "图标检测器（model.pt）", filename: "model.pt",
              url: "https://huggingface.co/microsoft/OmniParser-v2.0/resolve/main/icon_detect/model.pt",
              isZip: false, subdir: nil),
    ]

    var modelReady: Bool { Self.modelItems[0].present }   // model.pt(文字 OCR 用 Vision,无需权重)

    /// 运行用 server.py:优先 `~/.wai/omniparser/server.py`(启动时物化的),回退 bundle。
    private var serverScript: String? {
        let materialized = Self.modelsDir.appendingPathComponent("server.py").path
        if FileManager.default.fileExists(atPath: materialized) { return materialized }
        return AppPaths.toolScript("omniparser/server.py")
    }

    /// bundle 内 tools/omniparser 目录(bootstrap 的源;requirements 也在此)。
    private func bundledToolDir() -> URL? {
        AppPaths.toolScript("omniparser/server.py")
            .map { URL(fileURLWithPath: ($0 as NSString).deletingLastPathComponent) }
    }

    var port: Int {
        let v = UserDefaults.standard.integer(forKey: SettingsKeys.computerUsePort)
        return v == 0 ? 8791 : v
    }

    // MARK: - 启动时写入 ~/.wai 环境

    /// 启动时把 `~/.wai/omniparser/` 环境写好:建目录 + 从 bundle 拷 server.py / requirements.txt
    /// (每次覆盖以跟随 app 版本)。**不含** venv 与模型(重、需下载)。无条件调用(与开关无关)。
    func bootstrapWorkspace() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.modelsDir, withIntermediateDirectories: true)
        if let src = bundledToolDir() {
            for f in ["server.py", "requirements.txt"] {
                let s = src.appendingPathComponent(f)
                let d = Self.modelsDir.appendingPathComponent(f)
                if fm.fileExists(atPath: s.path) {
                    try? fm.removeItem(at: d)
                    try? fm.copyItem(at: s, to: d)
                }
            }
        }
        writeVisionLevel()   // 把 Vision 识别档同步给 sidecar
        refresh()
    }

    /// 写 Vision 识别档到 `~/.wai/omniparser/ocr_level`(sidecar **每次 parse 热读** → 即时切档,
    /// 无需重启服务)。内容:accurate | fast。
    func writeVisionLevel() {
        let level = UserDefaults.standard.string(forKey: SettingsKeys.computerUseVisionLevel) ?? "accurate"
        try? level.write(to: Self.modelsDir.appendingPathComponent("ocr_level"),
                         atomically: true, encoding: .utf8)
    }

    // MARK: - 检测

    /// 重探组件(工作区/venv/模型)+ 活性。启动与进页/操作后调用。
    func refresh() {
        workspaceReady = FileManager.default.fileExists(
            atPath: Self.modelsDir.appendingPathComponent("server.py").path)
        venvPython = detectVenvPython()
        modelsRevision &+= 1
        Task { [weak self] in
            guard let self else { return }
            let alive = await self.probeOnce()
            if alive {
                self.runState = (self.process?.isRunning == true) ? .online : .onlineExternal
            } else if self.process?.isRunning != true, self.runState != .starting {
                self.runState = .stopped
            }
        }
    }

    /// venv python 探测:设置手填 → `~/.wai/omniparser/.venv` → sidecar 脚本同目录 `.venv`
    /// (开发树:用户已建好的那个,免重装)。
    private func detectVenvPython() -> String? {
        let fm = FileManager.default
        if let p = UserDefaults.standard.nonEmpty(SettingsKeys.computerUsePythonPath),
           fm.isExecutableFile(atPath: p) { return p }
        let canonical = Self.venvDir.appendingPathComponent("bin/python").path
        if fm.isExecutableFile(atPath: canonical) { return canonical }
        if let script = AppPaths.toolScript("omniparser/server.py") {
            let devVenv = (script as NSString).deletingLastPathComponent + "/.venv/bin/python"
            if fm.isExecutableFile(atPath: devVenv) { return devVenv }
        }
        return nil
    }

    var ready: Bool { venvPython != nil && modelReady }

    // MARK: - 生命周期

    func startIfEnabled() {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.computerUseEnabled),
              d.bool(forKey: SettingsKeys.computerUseAutoStart) else { return }
        refresh()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, self.runState == .stopped, self.ready else { return }
            self.start()
        }
    }

    func start() {
        guard process?.isRunning != true, runState != .onlineExternal else { return }
        guard let py = venvPython ?? detectVenvPython() else {
            lastError = "Python 环境未就绪 —— 先在下方「准备环境」装依赖"; runState = .failed; return
        }
        guard let script = serverScript else {
            lastError = "找不到 server.py(工作区未初始化)"; runState = .failed; return
        }
        guard modelReady else {
            lastError = "缺 model.pt —— 先在下方下载或手动放入模型"; runState = .failed; return
        }
        lastError = nil
        runState = .starting
        launch(python: py, script: script)
    }

    private func launch(python: String, script: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = [script]
        var env = ProcessInfo.processInfo.environment
        env["PORT"] = String(port)
        env["WAI_OMNIPARSER_MODELS"] = Self.modelsDir.path
        env["OMNIPARSER_OCR"] = UserDefaults.standard.bool(forKey: SettingsKeys.computerUseOCR) ? "1" : "0"
        // 父进程守望:sidecar 据此在 Waisland 消失(含强退/崩溃)时自杀,不留孤儿。
        env["WAI_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        p.environment = env
        let log = Self.logHandle("/tmp/wai-omniparser.log")
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { [weak self] terminatedProcess in
            Task { @MainActor in self?.endLaunch(terminatedProcess) }
        }
        do { try p.run() } catch {
            runState = .failed
            lastError = "启动失败:\(error.localizedDescription)"
            return
        }
        process = p
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled, self.process === p else { return }
                let alive = await self.probeOnce()
                // 探测期间可能已停止或换了子进程,迟到的结果只对发起它的那个子进程生效。
                guard !Task.isCancelled, self.process === p else { return }
                if alive, p.isRunning { self.runState = .online; return }
            }
            guard let self, !Task.isCancelled else { return }
            self.endLaunch(p, error: "60 秒内未就绪,日志:/tmp/wai-omniparser.log")
        }
    }

    /// 子进程收场的唯一出口,只认当前这一个子进程。还活着就先结束它,状态等它真正退出
    /// 再改,免得端口仍被占着却显示可以再启动。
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
        guard runState == .starting else {
            if runState != .stopped { runState = .stopped }
            return
        }
        if lastError == nil { lastError = "服务退出,日志:/tmp/wai-omniparser.log" }
        runState = .failed
    }

    func stop() {
        probeTask?.cancel()
        runState = .stopped
        guard let p = process, p.isRunning else { process = nil; return }
        p.terminate()
        process = nil
    }

    func restart() {
        stop()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.start()
        }
    }

    // MARK: - 健康探测

    func probeOnce() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url); req.timeoutInterval = 3
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            ocrOnline = obj["ocr"] as? Bool
            return (obj["ok"] as? Bool) == true
        }
        return false
    }

    // MARK: - 模型获取(手动放置 or URL 下载安装)

    /// 下载所有缺失模型项。
    func downloadMissing() {
        Task { for item in Self.modelItems where !item.present { await downloadItemAsync(item) } }
    }

    /// 下载单个模型项(设置页每行的「下载」按钮)。
    func downloadOne(_ item: ModelItem) {
        Task { await downloadItemAsync(item) }
    }

    private func downloadItemAsync(_ item: ModelItem) async {
        guard !busy else { return }
        busy = true; downloadingID = item.id; lastError = nil
        activity = "下载 \(item.filename)…"
        defer { busy = false; downloadingID = nil; activity = ""; refresh() }
        let fm = FileManager.default
        try? fm.createDirectory(at: item.dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if item.isZip {
            let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
            guard await Self.download(item.url, to: tmp) else {
                lastError = "\(item.filename) 下载失败(代理慢?也可手动解压到 \(item.dest.deletingLastPathComponent().path))"
                return
            }
            activity = "解压 \(item.filename)…"
            Self.unzip(tmp, into: item.dest.deletingLastPathComponent())
            try? fm.removeItem(at: tmp)
            if !item.present { lastError = "\(item.filename) 解压后未找到,检查 zip 内容" }
        } else {
            guard await Self.download(item.url, to: item.dest) else {
                lastError = "\(item.filename) 下载失败(代理慢?也可手动放到 \(item.dest.path))"
                return
            }
        }
    }

    /// 准备 Python 环境:在 `~/.wai/omniparser/.venv` 建 venv 并按 requirements 安装依赖。
    /// 重活、耗时,用户手动触发;日志 /tmp/wai-omniparser-setup.log。
    func setupEnvironment() {
        guard !busy else { return }
        // requirements:优先物化的 ~/.wai 副本,回退 bundle。
        let materializedReqs = Self.modelsDir.appendingPathComponent("requirements.txt").path
        let reqs = FileManager.default.fileExists(atPath: materializedReqs)
            ? materializedReqs
            : (serverScript.map { ($0 as NSString).deletingLastPathComponent + "/requirements.txt" } ?? materializedReqs)
        let venvPath = Self.venvDir.path
        busy = true; lastError = nil
        activity = "创建 venv + 安装依赖(较久,看 /tmp/wai-omniparser-setup.log)…"
        Task { [weak self] in
            let ok = await Task.detached { () -> Bool in
                let py311 = ["/opt/homebrew/bin/python3.11", "/usr/local/bin/python3.11", "/opt/homebrew/bin/python3"]
                    .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
                let log = Self.logHandle("/tmp/wai-omniparser-setup.log")
                func run(_ exe: String, _ args: [String]) -> Bool {
                    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
                    p.standardOutput = log; p.standardError = log
                    do { try p.run() } catch { return false }
                    p.waitUntilExit(); return p.terminationStatus == 0
                }
                if !FileManager.default.fileExists(atPath: venvPath + "/bin/python") {
                    guard run(py311, ["-m", "venv", venvPath]) else { return false }
                }
                // 用 venv 的 `python -m pip`(不用 bin/pip:venv 被挪动后其 shebang 会失效)。
                let py = venvPath + "/bin/python"
                _ = run(py, ["-m", "pip", "install", "-q", "--upgrade", "pip"])
                return run(py, ["-m", "pip", "install", "-q", "-r", reqs])
            }.value
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.activity = ""
                if !ok { self.lastError = "装依赖失败,看 /tmp/wai-omniparser-setup.log" }
                self.refresh()
            }
        }
    }

    // MARK: - helpers

    nonisolated private static func download(_ urlStr: String, to dest: URL) async -> Bool {
        guard let url = URL(string: urlStr) else { return false }
        var req = URLRequest(url: url); req.timeoutInterval = 600
        guard let (tmp, resp) = try? await URLSession.shared.download(for: req),
              (resp as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true else { return false }
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: tmp, to: dest); return true } catch { return false }
    }

    nonisolated private static func unzip(_ zip: URL, into dir: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-o", zip.path, "-d", dir.path]
        try? p.run(); p.waitUntilExit()
    }

    nonisolated private static func logHandle(_ path: String) -> FileHandle {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let h = FileHandle(forWritingAtPath: path) ?? .nullDevice
        h.seekToEndOfFile()
        return h
    }
}
