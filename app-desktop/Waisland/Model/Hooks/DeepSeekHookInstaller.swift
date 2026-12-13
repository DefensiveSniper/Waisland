import Foundation

/// DeepSeek Harness:在每个 profile 的 patch 层按绝对路径挂上 WAI 自带的只观察插件(`DeepSeekHookPlugin`)。
/// 不走 Harness 的 hooks-claude-code 桥接:桌面版不带它,profile 里解析到的是命令行版,版本对不上,也不报等待授权。
/// patch 里有 `!!js` 标签,不做 YAML 往返:只在标记行之间增删文本,其余字节原样保留。
struct DeepSeekHookInstaller: HookInstaller {
    static let pluginId = "wai-hooks"
    static let beginMarker = "# >>> wai managed block >>> do not edit; remove the whole block to uninstall"
    static let endMarker = "# <<< wai managed block <<<"

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var defaultProfilesRoot: URL { home.appendingPathComponent(".dsh/profiles") }
    static var defaultPluginDirectory: URL { home.appendingPathComponent(".wai/dsh-plugin") }
    /// 旧版装的 hooks-claude-code 配置,更新时一并删掉
    static var defaultLegacyHooksConfig: URL { home.appendingPathComponent(".wai/hooks/dsh-hooks.json") }

    let profilesRoot: URL
    let pluginDirectory: URL
    let legacyHooksConfig: URL
    var source: HookSource { .deepseek }

    init(profilesRoot: URL = DeepSeekHookInstaller.defaultProfilesRoot,
         pluginDirectory: URL = DeepSeekHookInstaller.defaultPluginDirectory,
         legacyHooksConfig: URL = DeepSeekHookInstaller.defaultLegacyHooksConfig) {
        self.profilesRoot = profilesRoot
        self.pluginDirectory = pluginDirectory
        self.legacyHooksConfig = legacyHooksConfig
    }

    var pluginURL: URL { pluginDirectory.appendingPathComponent("wai-hooks-\(DeepSeekHookPlugin.version).js") }
    var packageURL: URL { pluginDirectory.appendingPathComponent("package.json") }

    /// 有 cordis.yml 或 cordis.patch.yml 的子目录就是一个 profile;desktop 排最前
    var profiles: [URL] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: profilesRoot.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "node_modules" }
        let dirs: [URL] = names.map { profilesRoot.appendingPathComponent($0, isDirectory: true) }
        let found: [URL] = dirs.filter { dir in
            fm.fileExists(atPath: dir.appendingPathComponent("cordis.yml").path)
                || fm.fileExists(atPath: dir.appendingPathComponent("cordis.patch.yml").path)
        }
        return found.sorted { a, b in
            let aDesktop = a.lastPathComponent == "desktop", bDesktop = b.lastPathComponent == "desktop"
            if aDesktop != bDesktop { return aDesktop }
            return a.lastPathComponent < b.lastPathComponent
        }
    }

    /// 状态行里说「装在哪」用的那份 patch(桌面版的 profile)
    var patchURL: URL {
        (profiles.first ?? profilesRoot.appendingPathComponent("desktop")).appendingPathComponent("cordis.patch.yml")
    }

    private func patch(_ profile: URL) -> URL { profile.appendingPathComponent("cordis.patch.yml") }

    /// 插件目录里旧版本的插件文件
    private var stalePlugins: [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pluginDirectory.path)) ?? []
        return names.filter { $0.hasPrefix("wai-hooks-") && $0.hasSuffix(".js") && $0 != pluginURL.lastPathComponent }
            .map { pluginDirectory.appendingPathComponent($0) }
    }

    func status() -> HookInstallStatus {
        let profiles = self.profiles
        guard !profiles.isEmpty else { return .bridgeMissing }
        let blocks = profiles.map { profile in
            Self.managedBlock(in: HookFileIO.read(patch(profile)).map { String(decoding: $0, as: UTF8.self) } ?? "")
        }
        let pluginCurrent = HookFileIO.read(pluginURL) == Data(DeepSeekHookPlugin.source.utf8)
        let leftovers = HookFileIO.read(legacyHooksConfig) != nil || !stalePlugins.isEmpty
        if blocks.allSatisfy({ $0 == nil }), !pluginCurrent, !leftovers { return .notInstalled }
        if blocks.allSatisfy({ $0 == managedBlock() }), pluginCurrent, !leftovers { return .installed }
        return .outdated
    }

    func plan() throws -> HookInstallPlan {
        var files: [HookInstallPlan.FileChange] = [
            .init(url: pluginURL, before: HookFileIO.read(pluginURL), after: Data(DeepSeekHookPlugin.source.utf8)),
            .init(url: packageURL, before: HookFileIO.read(packageURL), after: Data(DeepSeekHookPlugin.packageJSON.utf8)),
        ]
        for profile in profiles {
            let url = patch(profile)
            let before = HookFileIO.read(url)
            let patched = try Self.insert(block: managedBlock(),
                                          into: before.map { String(decoding: $0, as: UTF8.self) } ?? "",
                                          path: url.path)
            files.append(.init(url: url, before: before, after: Data(patched.utf8)))
        }
        files += cleanup()
        var plan = HookInstallPlan(files: files)
        if !plan.isNoop {
            plan.notes.append("DeepSeek Harness 只在启动时加载插件,装好后重启它才生效。")
        }
        return plan
    }

    func uninstallPlan() throws -> HookInstallPlan {
        var files: [HookInstallPlan.FileChange] = []
        for profile in profiles {
            let url = patch(profile)
            let before = HookFileIO.read(url)
            let text = before.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let after = Self.uninstalled(text).map { $0 == text ? before : Data($0.utf8) } ?? nil
            files.append(.init(url: url, before: before, after: after))
        }
        for url in [pluginURL, packageURL] {
            if let data = HookFileIO.read(url) { files.append(.init(url: url, before: data, after: nil)) }
        }
        files += cleanup()
        return HookInstallPlan(files: files)
    }

    /// 旧版本插件文件与旧版桥接配置
    private func cleanup() -> [HookInstallPlan.FileChange] {
        (stalePlugins + [legacyHooksConfig]).compactMap { url in
            HookFileIO.read(url).map { .init(url: url, before: $0, after: nil) }
        }
    }

    /// patch 层的一条 insert,name 是插件文件的绝对路径
    func managedBlock() -> String {
        [
            Self.beginMarker,
            "- insert:",
            "    - id: \(Self.pluginId)",
            "      name: \(HookJSON.quote(pluginURL.standardizedFileURL.path))",
            Self.endMarker,
        ].joined(separator: "\n") + "\n"
    }

    // MARK: - 标记块的文本增删

    static func managedBlock(in text: String) -> String? {
        guard let range = blockRange(in: text) else { return nil }
        return String(text[range])
    }

    /// 已有块原位替换;否则追加到末尾(与前文空一行)。整份只有 `[]` 时替换掉它。
    static func insert(block: String, into text: String, path: String) throws -> String {
        if let range = blockRange(in: text) {
            var out = text
            out.replaceSubrange(range, with: block)
            return out
        }
        let meaningful = text.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        if meaningful == ["[]"] {
            let lines = text.components(separatedBy: "\n").map {
                $0.trimmingCharacters(in: .whitespaces) == "[]" ? block.trimmingCharacters(in: .newlines) : $0
            }
            let joined = lines.joined(separator: "\n")
            return joined.hasSuffix("\n") ? joined : joined + "\n"
        }
        if meaningful.first?.hasPrefix("[") == true {
            throw HookInstallError.unsupportedLayout(path: path, reason: "顶层是流式数组,无法追加条目")
        }
        if meaningful.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return block
        }
        let base = text.hasSuffix("\n") ? text : text + "\n"
        return base + "\n" + block
    }

    /// 卸载后的 patch 文本;只剩注释时补回 `[]` 保持是合法的空数组,什么都不剩返回 nil(删文件)。
    static func uninstalled(_ text: String) -> String? {
        let removed = remove(from: text)
        guard removed != text else { return text }
        let lines = removed.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.allSatisfy(\.isEmpty) { return nil }
        if lines.allSatisfy({ $0.isEmpty || $0.hasPrefix("#") }) {
            return (removed.hasSuffix("\n") ? removed : removed + "\n") + "[]\n"
        }
        return removed
    }

    /// 去掉标记块,连同安装时补上的那一个前置空行。
    static func remove(from text: String) -> String {
        guard let range = blockRange(in: text) else { return text }
        var start = range.lowerBound
        if text[..<start].hasSuffix("\n\n") { start = text.index(before: start) }
        var out = text
        out.removeSubrange(start..<range.upperBound)
        return out
    }

    /// 从开始标记行首到结束标记行尾(含换行)。
    private static func blockRange(in text: String) -> Range<String.Index>? {
        guard let begin = text.range(of: beginMarker),
              let end = text.range(of: endMarker, range: begin.upperBound..<text.endIndex) else { return nil }
        let lineStart = text[..<begin.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) }
            ?? text.startIndex
        var upper = end.upperBound
        if upper < text.endIndex, text[upper] == "\n" { upper = text.index(after: upper) }
        return lineStart..<upper
    }
}
