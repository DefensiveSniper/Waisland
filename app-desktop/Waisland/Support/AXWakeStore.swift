import AppKit
import ApplicationServices
import Foundation

/// computer-use 的「向 app 要 AX 树」名单(`~/.wai/ax-wake/list.json`)。**岛是唯一写入方**:
/// 内核只读名单,唤醒结果追加进 `observations.jsonl`,岛在启动、每轮结束、MCP 调用时合并。
///
/// 每个条目以 bundle id 为键,分两部分:
/// - 事实(framework / wake / verified / before / after / app_version):按 `updated_at` 新者胜。
/// - 策略(policy.enabled / policy.cef_relaunch):只由 CEF 重启卡片的选择或 `ax_wake_set` 写,
///   自动学习永远不碰。
/// 时间戳一律 UTC ISO-8601(毫秒),同格式下字符串序即时间序。
/// 框架识别规则与内核 `computer/ax_wake.rs` 的 `classify` 一致,改一边必须改另一边。
enum AXWakeStore {
    static var dir: URL { AppPaths.axWakeRoot }
    static var listURL: URL { dir.appendingPathComponent("list.json") }
    static var observationsURL: URL { dir.appendingPathComponent("observations.jsonl") }

    /// 所有读改写串在一条队列上 —— 同进程内的唯一写者。
    private static let queue = DispatchQueue(label: "wai.ax-wake")

    typealias Entry = [String: Any]

    // MARK: - 合并

    /// 内置种子 + 观察记录并入名单。幂等,随时可调。
    static func sync() {
        queue.sync { _sync() }
    }

    private static func _sync() {
        var apps = loadApps()
        var changed = false
        if let url = Bundle.main.url(forResource: "seed", withExtension: "json", subdirectory: "AXWake"),
           let data = try? Data(contentsOf: url),
           let seed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let seedApps = seed["apps"] as? [String: Entry] {
            for (id, s) in seedApps where isNewer(s, than: apps[id]) {
                apps[id] = mergingFacts(s, into: apps[id])
                changed = true
            }
        }
        // 先把观察文件改名再读:内核随时在追加,改名后的新追加落到新文件,不会丢。
        let fm = FileManager.default
        let taking = dir.appendingPathComponent("observations.merging.jsonl")
        if !fm.fileExists(atPath: taking.path), fm.fileExists(atPath: observationsURL.path) {
            try? fm.moveItem(at: observationsURL, to: taking)
        }
        if let text = try? String(contentsOf: taking, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let obs = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      let id = obs["bundle_id"] as? String else { continue }
                changed = apply(obs, to: &apps[id]) || changed
            }
        }
        if changed { save(apps) }
        try? fm.removeItem(at: taking)
    }

    /// 一条观察并入条目。返回是否改动。
    private static func apply(_ obs: [String: Any], to entry: inout Entry?) -> Bool {
        let at = obs["at"] as? String ?? now()
        switch obs["kind"] as? String {
        case "policy":
            var e = entry ?? [:]
            var policy = e["policy"] as? [String: Any] ?? [:]
            if let v = obs["cef_relaunch"] { policy["cef_relaunch"] = v }
            policy["updated_at"] = at
            e["policy"] = policy
            entry = e
            return true
        case "wake":
            if let e = entry, (e["updated_at"] as? String ?? "") >= at { return false }
            var facts: Entry = ["updated_at": at, "source": "learned"]
            for k in ["name", "app_version", "framework", "verified", "before", "after"] {
                facts[k] = obs[k]
            }
            let before = obs["before"] as? Int ?? 0, after = obs["after"] as? Int ?? 0
            // 要了完全没反应、又不是 CEF(它还有带参重启这条路)→ 记成要不出来,版本变了再试。
            // 涨了但没过线(小窗口本来就元素少)仍算有效,保留原唤醒方式。
            if obs["verified"] as? String == "failed", after <= before, obs["framework"] as? String != "cef" {
                facts["wake"] = "none"
            } else {
                facts["wake"] = obs["wake"]
            }
            entry = mergingFacts(facts, into: entry)
            return true
        default:
            return false
        }
    }

    private static func isNewer(_ facts: Entry, than entry: Entry?) -> Bool {
        (facts["updated_at"] as? String ?? "") > (entry?["updated_at"] as? String ?? "")
    }

    /// 只覆盖事实字段,策略原样保留。
    private static func mergingFacts(_ facts: Entry, into entry: Entry?) -> Entry {
        var e = entry ?? [:]
        for (k, v) in facts where k != "policy" { e[k] = v }
        return e
    }

    // MARK: - 读写

    private static func loadApps() -> [String: Entry] {
        guard let data = try? Data(contentsOf: listURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return obj["apps"] as? [String: Entry] ?? [:]
    }

    private static func save(_ apps: [String: Entry]) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let obj: [String: Any] = ["version": 1, "apps": apps]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: listURL, options: .atomic)
    }

    static func now() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: Date())
    }

    // MARK: - MCP 工具

    /// `ax_wake_list`:整张名单,或按 bundle id / 名字筛一个。
    static func list(app: String?) -> [String: Entry] {
        queue.sync {
            _sync()
            let apps = loadApps()
            guard let q = app?.lowercased(), !q.isEmpty else { return apps }
            return apps.filter { id, e in
                id.lowercased() == q || (e["name"] as? String)?.lowercased().contains(q) == true
            }
        }
    }

    /// `ax_wake_scan`:静态扫描 bundle,只读文件,不碰在跑的进程。`apps` 为空 = 扫 /Applications 全部。
    static func scan(apps names: [String]) -> [[String: Any]] {
        queue.sync {
            _sync()
            var apps = loadApps()
            var out: [[String: Any]] = []
            for url in bundles(matching: names) {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { continue }
                let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
                    ?? bundle.infoDictionary?["CFBundleVersion"] as? String
                let framework = detect(url)
                let name = url.deletingPathExtension().lastPathComponent
                var row: [String: Any] = ["bundle_id": id, "name": name, "framework": framework]
                // 已验证过、版本没变(或种子不分版本)的条目不被扫描结果降级(扫描只是推断)。
                if let e = apps[id], e["verified"] != nil,
                   e["app_version"] == nil || e["app_version"] as? String == version {
                    row["kept"] = "已有验证记录,保留"
                } else {
                    var facts: Entry = ["name": name, "framework": framework, "app_version": version as Any,
                                        "source": "scanned", "updated_at": now()]
                    facts["wake"] = wake(for: framework)
                    apps[id] = mergingFacts(facts, into: apps[id])
                }
                out.append(row)
            }
            save(apps)
            return out
        }
    }

    /// `ax_wake_set`:改策略字段(只在用户明确要求时由模型调用)。
    static func set(bundleID: String, enabled: Bool?, cefRelaunch: String?) -> Entry? {
        queue.sync {
            _sync()
            var apps = loadApps()
            var e = apps[bundleID] ?? [:]
            var policy = e["policy"] as? [String: Any] ?? [:]
            if let enabled { policy["enabled"] = enabled }
            if let cefRelaunch { policy["cef_relaunch"] = cefRelaunch }
            policy["updated_at"] = now()
            e["policy"] = policy
            apps[bundleID] = e
            save(apps)
            return e
        }
    }

    /// `ax_wake_verify`:对一个**在跑**的 app 真去要一次树,报前后元素数。属性撤不回,只对用户点名的 app 用。
    static func verify(app: String) -> [String: Any] {
        guard let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.caseInsensitiveCompare(app) == .orderedSame
                || $0.bundleIdentifier == app
                || $0.bundleURL?.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(app) == .orderedSame
        }), let url = running.bundleURL, let id = running.bundleIdentifier else {
            return ["ok": false, "message": "没有找到正在运行的「\(app)」,请先打开它"]
        }
        let framework = queue.sync { () -> String in
            _sync()
            let e = loadApps()[id]
            return e?["framework"] as? String ?? detect(url)
        }
        guard let attr = ["manual": "AXManualAccessibility", "eui": "AXEnhancedUserInterface"][wake(for: framework) ?? "manual"] else {
            return ["ok": false, "message": "「\(app)」是\(framework),不需要/无法唤醒"]
        }
        let ax = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 3)
        let before = interactiveCount(ax)
        AXUIElementSetAttributeValue(ax, attr as CFString, kCFBooleanTrue)
        var after = before
        for _ in 0..<32 {   // 最多 8s:Chromium 有 2s 防抖,Electron 实测 2–7s
            Thread.sleep(forTimeInterval: 0.25)
            after = interactiveCount(ax)
            if after > before + 10 { Thread.sleep(forTimeInterval: 0.5); after = interactiveCount(ax); break }
        }
        let ok = after >= 30
        let line: [String: Any] = ["kind": "wake", "bundle_id": id, "name": running.localizedName ?? app,
                                   "app_version": Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as Any,
                                   "framework": framework, "wake": attr == "AXManualAccessibility" ? "manual" : "eui",
                                   "verified": ok ? "ok" : "failed", "before": before, "after": after, "at": now()]
        queue.sync {
            var apps = loadApps()
            _ = apply(line, to: &apps[id])
            save(apps)
        }
        return ["ok": ok, "bundle_id": id, "framework": framework, "attribute": attr,
                "before": before, "after": after]
    }

    // MARK: - 识别(与内核 ax_wake.rs 同规则)

    static func wake(for framework: String) -> String? {
        switch framework {
        case "electron": return "manual"
        case "chromium", "cef", "flutter": return "eui"
        default: return nil
        }
    }

    static func detect(_ app: URL) -> String {
        let fm = FileManager.default
        let fw = app.appendingPathComponent("Contents/Frameworks")
        let names = (try? fm.contentsOfDirectory(atPath: fw.path)) ?? []
        if names.contains("Electron Framework.framework") { return "electron" }
        if names.contains("Chromium Embedded Framework.framework") { return "cef" }
        if names.contains("FlutterMacOS.framework") { return "flutter" }
        let frameworks = names.filter { $0.hasSuffix(".framework") }
        let isRenderer = { (n: String) in n.hasSuffix("Helper (Renderer).app") }
        let rendererHelper = names.contains(where: isRenderer) || frameworks.contains { f in
            ["Versions/Current/Helpers", "Helpers"].contains { sub in
                ((try? fm.contentsOfDirectory(atPath: fw.appendingPathComponent(f).appendingPathComponent(sub).path)) ?? [])
                    .contains(where: isRenderer)
            }
        }
        guard rendererHelper else { return "unknown" }
        // 改名的 Electron(QQNT)与 Chromium 外壳(Lark)只能看主框架二进制里有没有 Electron/。
        let main = frameworks.compactMap { f -> (Int, URL)? in
            let bin = fw.appendingPathComponent(f).appendingPathComponent(String(f.dropLast(".framework".count)))
            guard let size = (try? bin.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
            return (size, bin)
        }.max { $0.0 < $1.0 }?.1
        if let main, let data = try? Data(contentsOf: main, options: .alwaysMapped),
           data.range(of: Data("Electron/".utf8)) != nil {
            return "electron"
        }
        return "chromium"
    }

    private static func bundles(matching names: [String]) -> [URL] {
        let fm = FileManager.default
        let dirs = ["/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let all = dirs.flatMap { d in
            ((try? fm.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".app") }
                .map { URL(fileURLWithPath: d).appendingPathComponent($0) }
        }
        guard !names.isEmpty else { return all }
        let wanted = names.map { $0.lowercased() }
        return all.filter { url in
            let stem = url.deletingPathExtension().lastPathComponent.lowercased()
            let id = Bundle(url: url)?.bundleIdentifier?.lowercased()
            return wanted.contains { $0 == stem || $0 == id || stem.contains($0) }
        }
    }

    /// 窗口里可交互元素数(与内核「可标号」的口径近似:按钮/链接/输入/勾选等)。
    private static func interactiveCount(_ app: AXUIElement) -> Int {
        let roles: Set<String> = ["AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox",
                                  "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton",
                                  "AXSlider", "AXTab", "AXCell", "AXRow"]
        var count = 0, budget = 4000
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 40, budget > 0 else { return }
            budget -= 1
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
            if let r = role as? String, roles.contains(r) { count += 1 }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
               let arr = kids as? [AXUIElement] {
                arr.forEach { walk($0, depth + 1) }
            }
        }
        var wins: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &wins) == .success,
           let arr = wins as? [AXUIElement] {
            arr.forEach { walk($0, 0) }
        }
        return count
    }
}
