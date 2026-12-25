import Foundation

/// 资源 / 工具链路径解析(代码审查 2026-06-12:消除散落各处的硬编码开发树路径)。
///
/// 散落各处的开发树绝对路径换机器即失效,会让自进化 pipeline、工具脚本、声音回退
/// 静默罢工。这里集中为单点:app bundle 优先,开发树回退(WAISLAND_PROJECT_ROOT 可
/// 覆盖),关键脚本缺失时由调用方记录一次,而非用死路径静默失效。
///
/// 注:工程工具源在 app-desktop/tools/,由 build-app.sh 拷入 Contents/Resources/tools,bundle
/// 分支才在打包构建中生效;否则仅开发树(从源码运行)可用。根 tools/ 只放开发脚本,不入包。
enum AppPaths {
    /// 开发树根(仅作回退)。WAISLAND_PROJECT_ROOT 可覆盖;否则从可执行文件向上找
    /// 带 Package.swift 的目录(.build/<triple>/<config>/Waisland → 仓库根)。
    /// 找不到返回空串 —— 调用方一律 fileExists 判断后降级,不会用死路径静默失效。
    static var devRoot: String {
        if let override = ProcessInfo.processInfo.environment["WAISLAND_PROJECT_ROOT"],
           !override.isEmpty { return override }
        return resolvedDevRoot
    }

    private static let resolvedDevRoot: String = {
        guard var dir = Bundle.main.executableURL?.resolvingSymlinksInPath()
            .deletingLastPathComponent() else { return "" }
        for _ in 0..<6 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("Package.swift").path) { return dir.path }
            dir.deleteLastPathComponent()
        }
        return ""
    }()

    /// skills / skysight 数据根。环境变量与 Python 侧同名(skill_store.py、daily.py 已认),
    /// 离屏出图与自检可指到夹具目录,不拿用户真实的记忆面当样例。
    static var skillsRoot: URL { learnedRoot("WAI_SKILLS_ROOT", "skills") }
    static var skysightRoot: URL { learnedRoot("WAI_SKYSIGHT_ROOT", "skysight") }
    static var wikiRoot: URL { learnedRoot("WAI_WIKI_ROOT", "wiki") }
    static var sidechatsRoot: URL { DataLayout.directory("sidechats") }
    /// 内置浏览器的资料目录(cookie、localStorage、缓存),跨启动保留登录。
    static var browserProfileRoot: URL { dataRoot("WAI_BROWSER_ROOT", default: ".wai/browser") }
    /// 后台命令的登记表(「后台任务」面板)
    static var backgroundTasksFile: URL {
        dataRoot("WAI_BACKGROUND_TASKS_ROOT", default: ".wai/background-tasks").appendingPathComponent("records.json")
    }
    /// 空间(WAI 做的常驻小网页)的根目录,每个空间一个文件夹。与内核同认 `WAI_HOME`(内核写 `$WAI_HOME/spaces`)。
    static var spacesRoot: URL {
        if let home = ProcessInfo.processInfo.environment["WAI_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("spaces", isDirectory: true)
        }
        return dataRoot("WAI_SPACES_ROOT", default: ".wai/spaces")
    }
    /// computer-use 向 app 要 AX 树的名单目录。与内核同认 `WAI_HOME`(内核读 `$WAI_HOME/ax-wake`)。
    static var axWakeRoot: URL {
        if let home = ProcessInfo.processInfo.environment["WAI_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("ax-wake", isDirectory: true)
        }
        return dataRoot("WAI_AX_WAKE_ROOT", default: ".wai/ax-wake")
    }
    /// 科研运行根目录，优先读取 WAI_RESEARCH_ROOT，其次 WAI_HOME。
    static var researchRoot: URL {
        if let override = ProcessInfo.processInfo.environment["WAI_RESEARCH_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let home = ProcessInfo.processInfo.environment["WAI_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("research", isDirectory: true)
        }
        return dataRoot("WAI_RESEARCH_ROOT", default: ".wai/research")
    }

    /// 内置终端的命令与屏幕记录目录。优先认 `WAI_TERMINAL_ROOT`,其次 `WAI_HOME/terminal`,默认 `~/.wai/terminal`。
    static var terminalRoot: URL {
        if let override = ProcessInfo.processInfo.environment["WAI_TERMINAL_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let home = ProcessInfo.processInfo.environment["WAI_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("terminal", isDirectory: true)
        }
        return dataRoot("WAI_TERMINAL_ROOT", default: ".wai/terminal")
    }

    /// 内置终端的 zsh 集成目录(只读 shim,挂在 ZDOTDIR):bundle 优先,开发树回退。
    static func terminalZshDir() -> URL? {
        guard let root = toolsRoot() else { return nil }
        let dir = root.appendingPathComponent("terminal-zsh", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(".zlogin").path) ? dir : nil
    }

    private static func learnedRoot(_ key: String, _ name: String) -> URL {
        if let override = ProcessInfo.processInfo.environment[key], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return DataLayout.directory(name)
    }

    /// 给内核和 Python 工具的数据目录:内核调起的脚本也靠它和岛落在同一处。
    static var learnedEnvironment: [String: String] {
        [
            "WAI_SKILLS_ROOT": skillsRoot.path,
            "WAI_SKYSIGHT_ROOT": skysightRoot.path,
            "WAI_WIKI_ROOT": wikiRoot.path,
            "WAI_RESEARCH_ROOT": researchRoot.path,
        ]
    }

    private static func dataRoot(_ key: String, default relativePath: String) -> URL {
        if let override = ProcessInfo.processInfo.environment[key], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(relativePath, isDirectory: true)
    }

    /// tools/ 根:bundle(Contents/Resources/tools)优先,开发树 <root>/app-desktop/tools 回退;
    /// 以 evolve/pipeline.py 是否存在为判据。都不存在返回 nil。
    static func toolsRoot() -> URL? {
        let probe = "evolve/pipeline.py"
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("tools")
            if FileManager.default.fileExists(atPath: bundled.appendingPathComponent(probe).path) { return bundled }
        }
        let dev = URL(fileURLWithPath: devRoot).appendingPathComponent("app-desktop/tools")
        return FileManager.default.fileExists(atPath: dev.appendingPathComponent(probe).path) ? dev : nil
    }

    /// tools/ 下某脚本的绝对路径,存在才返回(否则 nil → 调用方记录并跳过)。
    static func toolScript(_ relativePath: String) -> String? {
        guard let root = toolsRoot() else { return nil }
        let path = root.appendingPathComponent(relativePath).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// 右侧面板代码预览的 highlight.js 资源目录:随包资源优先,开发树回退。
    static func highlightRoot() -> URL? {
        let probe = "preview.html"
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("highlight", isDirectory: true)
            if FileManager.default.fileExists(atPath: bundled.appendingPathComponent(probe).path) { return bundled }
        }
        let dev = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("app-desktop/Resources/highlight", isDirectory: true)
        return FileManager.default.fileExists(atPath: dev.appendingPathComponent(probe).path) ? dev : nil
    }

    /// 右侧面板 Word、Excel 预览的页面与库:bundle 优先,开发树回退。
    static func officeRoot() -> URL? {
        let probe = "preview.html"
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("office", isDirectory: true)
            if FileManager.default.fileExists(atPath: bundled.appendingPathComponent(probe).path) { return bundled }
        }
        let dev = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("app-desktop/Resources/office", isDirectory: true)
        return FileManager.default.fileExists(atPath: dev.appendingPathComponent(probe).path) ? dev : nil
    }

    /// 内置主题包根目录：随包资源优先，开发树回退。
    static func bundledThemesRoot() -> URL? {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("Themes", isDirectory: true)
            if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        }
        guard !devRoot.isEmpty else { return nil }
        let dev = URL(fileURLWithPath: devRoot)
            .appendingPathComponent("app-desktop/Resources/Themes", isDirectory: true)
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    /// 用户自定义主题包根目录：优先认 WAI_THEMES_ROOT，默认用户数据下的 themes 目录。
    static var userThemesRoot: URL {
        dataRoot("WAI_THEMES_ROOT", default: ".wai/themes")
    }

    /// wai-app-server helper 的绝对路径:bundle 优先,开发树 debug/release 回退。
    /// 前台桥和后台 Python 工具共用这一份二进制,但分别启动独立进程。
    static func waiAppServer() -> String? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/wai-app-server")
        if FileManager.default.fileExists(atPath: bundled.path) { return bundled.path }
        for variant in ["debug", "release"] {
            let dev = URL(fileURLWithPath: devRoot)
                .appendingPathComponent("wai/target/\(variant)/wai-app-server")
            if FileManager.default.fileExists(atPath: dev.path) { return dev.path }
        }
        return nil
    }

    /// Python 工具的统一运行环境:本地服务绕过系统代理,并显式传入 app-server 路径。
    static func toolEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.merging(learnedEnvironment) { _, new in new }
        env["no_proxy"] = "127.0.0.1,localhost"
        env["NO_PROXY"] = "127.0.0.1,localhost"
        env["WAI_PREFERENCES_DOMAIN"] = Bundle.main.bundleIdentifier
        if let executable = waiAppServer() { env["WAI_APP_SERVER"] = executable }
        return env
    }

    /// 后台拉起 pipeline 的 stderr 落点(O_APPEND 追加写:多个拉起点可能并发,一次性
    /// seek 到尾会互相覆盖,必须由内核保证每次 write 原子追加)。stderr 若丢进 nullDevice,
    /// pipeline 在写 evolve.log 之前的失败(import/语法错、python3 缺失)就是静默死亡且
    /// 无从追查。超过 1MB 从头截断,防异常刷屏无限膨胀;拿不到句柄时调用方回退 nullDevice。
    static func toolStderrHandle() -> FileHandle? {
        let dir = NSString(string: "~/.wai/evolve").expandingTildeInPath
        let path = dir + "/launcher-stderr.log"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int, size > 1_000_000 {
            try? fm.removeItem(atPath: path)
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// 合并后的统一 WAI 基础指令文件(prompt.md):bundle(Contents/Resources/prompt.md)优先,
    /// 开发树回退 <root>/wai/models-manager/prompt.md。岛以它作 model_instructions_file;
    /// 内核侧同一份已 include_str! 进 BASE_INSTRUCTIONS,故缺失时返回
    /// nil → 岛不传覆盖,内核回退到自带的同一份合并指令(优雅降级)。
    static func instructionsFile() -> String? {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("prompt.md")
            if FileManager.default.fileExists(atPath: bundled.path) { return bundled.path }
        }
        let dev = URL(fileURLWithPath: devRoot).appendingPathComponent("wai/models-manager/prompt.md")
        return FileManager.default.fileExists(atPath: dev.path) ? dev.path : nil
    }
}
