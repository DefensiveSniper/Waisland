import AppKit
import Combine
import Foundation

extension Notification.Name {
    static let waiThemeDidChange = Notification.Name("wai.themeDidChange")
}

struct ThemeSummary: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let subtitle: String?
    let order: Int
    let swatches: [ThemeColor]
    let isBuiltIn: Bool
    let isDefault: Bool
    let aboutIconURL: URL?

    init(from theme: ResolvedTheme) {
        id = theme.id
        name = theme.name
        subtitle = theme.subtitle
        order = theme.order
        swatches = theme.swatches
        isBuiltIn = theme.isBuiltIn
        isDefault = theme.isDefault
        aboutIconURL = theme.aboutIconURL
    }
}

/// 全应用主题单一事实源：同时提供 SwiftUI @Published 与 AppKit Notification 双通道。
@MainActor
final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()

    @Published private(set) var active: ResolvedTheme = .default
    @Published private(set) var available: [ThemeSummary] = [ThemeSummary(from: .default)]
    /// 主题统一以完整模式运行，不再暴露多档装饰开关。
    let ornamentLevel: ThemeOrnamentLevel = .full

    private let defaults: UserDefaults
    private let bundledRoot: URL?
    private let userRoot: URL?
    private let envOverrideID: String?
    private let watchEnabled: Bool
    private var catalog: [String: ResolvedTheme] = [ResolvedTheme.defaultID: .default]
    private var watchers: [DirectoryWatcher] = []
    private var pendingReload: DispatchWorkItem?

    init(
        defaults: UserDefaults = .standard,
        bundledRoot: URL? = AppPaths.bundledThemesRoot(),
        userRoot: URL? = AppPaths.userThemesRoot,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        watchUserDirectory: Bool = true
    ) {
        self.defaults = defaults
        self.bundledRoot = bundledRoot
        self.userRoot = userRoot
        let rawEnv = environment["WAI_THEME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.envOverrideID = (rawEnv?.isEmpty == false) ? rawEnv : nil
        self.watchEnabled = watchUserDirectory
        reload(clearImageCache: false, notify: false)
    }

    deinit {
        pendingReload?.cancel()
        watchers.forEach { $0.stop() }
    }

    func select(_ id: String) {
        let target = catalog[id] ?? .default
        if envOverrideID == nil {
            defaults.set(target.id, forKey: SettingsKeys.themeID)
        }
        guard active != target else { return }
        active = target
        rebuildWatchers()
        NotificationCenter.default.post(name: .waiThemeDidChange, object: self)
    }

    func isOrnamentActive(for required: ThemeOrnamentLevel = .subtle) -> Bool {
        !active.isDefault
    }

    func theme(for id: String) -> ResolvedTheme? {
        catalog[id]
    }

    /// 仅用于「设置 → 关于」与主题列表缩略图，绝不修改 NSApp.applicationIconImage。
    func aboutIconImage(for id: String? = nil) -> NSImage? {
        let resolved = id.flatMap { catalog[$0] } ?? active
        if let url = resolved.aboutIconURL, let img = ImageCache.image(at: url) {
            return img
        }
        return NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
    }

    func reload(clearImageCache: Bool = false, notify: Bool = true) {
        if clearImageCache, let userRoot {
            ImageCache.remove(prefix: userRoot.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        var nextCatalog: [String: ResolvedTheme] = [ResolvedTheme.defaultID: .default]

        if let bundledRoot {
            for theme in Self.scanDirectory(bundledRoot, isBuiltIn: true) {
                nextCatalog[theme.id] = theme
            }
        }
        // 用户目录同 id 整体覆写内置主题，便于本地修改与调试。
        if let userRoot {
            for theme in Self.scanDirectory(userRoot, isBuiltIn: false) {
                nextCatalog[theme.id] = theme
            }
        }

        catalog = nextCatalog
        available = nextCatalog.values
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.id < rhs.id
            }
            .map(ThemeSummary.init(from:))

        let desiredID = envOverrideID
            ?? defaults.nonEmpty(SettingsKeys.themeID)
            ?? ResolvedTheme.defaultID
        let nextActive = nextCatalog[desiredID] ?? .default
        let changed = active != nextActive
        active = nextActive
        rebuildWatchers()

        if notify && (changed || clearImageCache) {
            NotificationCenter.default.post(name: .waiThemeDidChange, object: self)
        }
    }

    private func rebuildWatchers() {
        watchers.forEach { $0.stop() }
        watchers = []
        guard watchEnabled, let userRoot else { return }
        var dirs: [URL] = []
        if FileManager.default.fileExists(atPath: userRoot.path) {
            dirs.append(userRoot)
        }
        if !active.isBuiltIn, let packDir = active.packDirectory,
           FileManager.default.fileExists(atPath: packDir.path) {
            dirs.append(packDir)
            let assetsDir = packDir.appendingPathComponent("assets", isDirectory: true)
            if FileManager.default.fileExists(atPath: assetsDir.path) {
                dirs.append(assetsDir)
            }
        }
        for dir in dirs {
            if let watcher = DirectoryWatcher(url: dir, onChange: { [weak self] in
                Task { @MainActor in self?.scheduleHotReload() }
            }) {
                watchers.append(watcher)
            }
        }
    }

    private func scheduleHotReload() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.reload(clearImageCache: true, notify: true) }
        }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private static func scanDirectory(_ root: URL, isBuiltIn: Bool) -> [ResolvedTheme] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [ResolvedTheme] = []
        let decoder = JSONDecoder()
        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let manifestURL = entry.appendingPathComponent("theme.json")
            guard fm.fileExists(atPath: manifestURL.path) else { continue }
            do {
                let data = try Data(contentsOf: manifestURL)
                let manifest = try decoder.decode(ThemeManifest.self, from: data)
                guard !manifest.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      manifest.id != ResolvedTheme.defaultID else { continue }
                results.append(ResolvedTheme.resolve(manifest: manifest, packDirectory: entry, isBuiltIn: isBuiltIn))
            } catch {
                fputs("[ThemeStore] skip invalid theme \(entry.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
        return results
    }
}

/// 基于 kqueue 的轻量目录变更监听，仅在用户主题目录存在时挂载。
private final class DirectoryWatcher: @unchecked Sendable {
    private var fd: CInt = -1
    private var source: DispatchSourceFileSystemObject?

    init?(url: URL, onChange: @escaping @Sendable () -> Void) {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        fd = descriptor
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: DispatchQueue.global(qos: .utility)
        )
        src.setEventHandler(handler: onChange)
        src.setCancelHandler { [descriptor] in close(descriptor) }
        source = src
        src.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        fd = -1
    }

    deinit {
        stop()
    }
}
