import SwiftUI

/// 会话记录里点到的链接与文件路径交给右侧面板打开。主窗口会话区经环境注入;
/// 岛上没有注入,点击照系统默认处理。按值相等,会话区重算时不惊动下面的正文视图。
struct TranscriptLinkRouter: Equatable {
    /// 相对路径依次试的目录:会话工作目录、主目录。
    let baseDirectories: [URL]
    let panel: RightPanelModel
    /// 知识库阅读区:点到另一页的互链就地跳过去
    var openWikiPage: (@MainActor (String) -> Void)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.panel === rhs.panel && lhs.baseDirectories == rhs.baseDirectories
    }

    /// 能进面板就打开并返回 true;mailto、不存在的文件等返回 false,交还系统处理。
    @MainActor
    func openLink(_ link: Any) -> Bool {
        if let openWikiPage, let page = WikiLibrary.pageID(fromLink: link) {
            openWikiPage(page)
            return true
        }
        let caller = panel.roll.focusedChat
        if SpacesModel.openLink(link) {
            let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
            if openWikiPage == nil, let caller, let id = url?.host?.lowercased(), SpaceLibrary.isValidID(id) {
                panel.roll.participated(.space(id), tab: nil, by: caller, action: .focus,
                                        summary: "用户从会话打开空间 space-\(id)", source: .user)
            }
            return true
        }
        guard let kind = Self.target(forLink: link, bases: baseDirectories) else { return false }
        open(kind)
        return true
    }

    /// 路径小标签(会话正文与输入框):文件与文件夹都开成文件标签,HTML 也在文件标签里预览
    @MainActor
    func openFileTab(_ url: URL) {
        open(.file(url))
    }

    @MainActor
    func openInlineCode(_ code: String) -> Bool {
        guard let kind = Self.target(forInlineCode: code, bases: baseDirectories) else { return false }
        open(kind)
        return true
    }

    @MainActor
    private func open(_ kind: RightPanelTab.Kind) {
        panel.open(kind)
        guard openWikiPage == nil, case .file(let url) = kind, let chat = panel.roll.focusedChat,
              let tab = panel.selectedTab, panel.accepts(chat) else { return }
        panel.roll.participated(.file(url.standardizedFileURL), tab: tab.id, by: chat, action: .focus,
                                summary: "用户从会话打开 f-\(tab.id.uuidString) \(url.path)", source: .user)
    }
}

extension TranscriptLinkRouter {
    /// 链接的去处:http(s) 进浏览器;本地路径(file://、绝对、`~`、相对)是存在的文件才进面板。
    static func target(forLink link: Any, bases: [URL],
                       fileManager: FileManager = .default) -> RightPanelTab.Kind? {
        let path: String
        if let url = link as? URL {
            switch url.scheme?.lowercased() {
            case "http", "https": return .web(url)
            case "file": path = url.path
            case nil: path = url.path.isEmpty ? url.absoluteString : url.path
            default: return nil
            }
        } else if let text = link as? String {
            if let url = URL(string: text), url.scheme != nil {
                return target(forLink: url, bases: bases, fileManager: fileManager)
            }
            path = text
        } else {
            return nil
        }
        return resolveFile(path, bases: bases, fileManager: fileManager).map(RightPanelTab.Kind.init(link:))
    }

    /// 行内代码只在像路径、且确有其文件时才算可点。
    static func target(forInlineCode code: String, bases: [URL],
                       fileManager: FileManager = .default) -> RightPanelTab.Kind? {
        let text = code.trimmingCharacters(in: .whitespaces)
        guard looksLikePath(text) else { return nil }
        return resolveFile(text, bases: bases, fileManager: fileManager).map(RightPanelTab.Kind.init(link:))
    }

    /// 像路径:绝对路径或 `~/` 开头;否则不能含空白,且带 `/` 或形如 `name.ext`。裸词与网址不算。
    static func looksLikePath(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 1024, !text.contains(where: \.isNewline) else { return false }
        if text.hasPrefix("/") || text.hasPrefix("~/") { return true }
        guard !text.contains(where: \.isWhitespace), !text.contains("://") else { return false }
        if text.contains("/") { return true }
        let name = text as NSString
        let ext = name.pathExtension
        return !ext.isEmpty && !name.deletingPathExtension.isEmpty
            && ext.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// 解析成存在的文件或文件夹(文件夹开成文件标签浏览);相对路径按 `bases` 依次试,末尾的 `:行号` 与 `#L行号` 也认。
    static func resolveFile(_ text: String, bases: [URL],
                            fileManager: FileManager = .default) -> URL? {
        var candidates = [text]
        if let stripped = strippingLineSuffix(text) { candidates.append(stripped) }
        for candidate in candidates where !candidate.isEmpty {
            let expanded = (candidate as NSString).expandingTildeInPath
            let urls = expanded.hasPrefix("/")
                ? [URL(fileURLWithPath: expanded)]
                : bases.map { $0.appendingPathComponent(expanded) }
            for url in urls {
                let standardized = url.standardizedFileURL
                if standardized.path != "/", fileManager.fileExists(atPath: standardized.path) {
                    return standardized
                }
            }
        }
        return nil
    }

    /// 相对路径的基准目录:会话 cwd、主目录,去重保序。
    static func baseDirectories(cwd: String?, home: URL) -> [URL] {
        var seen = Set<String>()
        return ([cwd].compactMap { $0 }.filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) } + [home])
            .filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private static func strippingLineSuffix(_ text: String) -> String? {
        for pattern in [#"#L\d+(-L?\d+)?$"#, #"(:\d+){1,2}$"#] {
            if let range = text.range(of: pattern, options: .regularExpression) {
                return String(text[..<range.lowerBound])
            }
        }
        return nil
    }
}

private struct TranscriptLinkRouterKey: EnvironmentKey {
    static let defaultValue: TranscriptLinkRouter? = nil
}

extension EnvironmentValues {
    /// 会话记录的链接去处;nil 时链接照系统默认打开,行内代码不可点。
    var transcriptLinkRouter: TranscriptLinkRouter? {
        get { self[TranscriptLinkRouterKey.self] }
        set { self[TranscriptLinkRouterKey.self] = newValue }
    }
}

/// 路径小标签的统一样式与尺寸常量(会话正文、用户气泡与输入框共用)
enum PathSlugStyle {
    static let text = NSColor(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xEE / 255, alpha: 1)
    static let fill = NSColor(red: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 0.14)
    static let hoverFill = NSColor(red: 0x5E / 255, green: 0xB3 / 255, blue: 0xE4 / 255, alpha: 0.26)
    static let cornerRadius: CGFloat = 5
    static let leftPad: CGFloat = 5
    static let rightPad: CGFloat = 5
    static let outerGap: CGFloat = 4
    static let iconWidth: CGFloat = 12
    static let iconGap: CGFloat = 4
    static let wrapPad: CGFloat = 3
}

/// 按文件夹与文件扩展名映射 SF Symbol 图标并着色
enum PathSlugIcon {
    private static let packageExtensions: Set<String> = [
        "app", "rtfd", "pages", "numbers", "key", "xcodeproj", "xcworkspace", "playground"
    ]
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mdx"]
    private static let wordExtensions: Set<String> = ["doc", "docx", "rtf", "rtfd", "pages", "odt"]
    private static let excelExtensions: Set<String> = ["xls", "xlsx", "xlsm", "xlsb", "csv", "tsv", "numbers", "ods"]
    private static let pptExtensions: Set<String> = ["ppt", "pptx", "key", "odp"]
    private static let plainTextExtensions: Set<String> = ["txt", "text", "log"]
    private static let shellExtensions: Set<String> = ["sh", "bash", "zsh", "fish", "command"]
    private static let shellNames: Set<String> = [".zshrc", ".bashrc", ".bash_profile", ".zprofile", ".profile"]
    private static let configExtensions: Set<String> = [
        "json", "jsonl", "jsonc", "yaml", "yml", "toml", "ini", "cfg", "conf", "xml", "plist", "entitlements", "env"
    ]
    private static let htmlExtensions: Set<String> = ["html", "htm", "xhtml"]
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico", "icns", "svg", "psd", "ai"
    ]
    private static let videoExtensions: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v", "flv"]
    private static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg", "aiff", "opus"]
    private static let archiveExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst", "dmg", "pkg"]
    private static let dbExtensions: Set<String> = ["db", "sqlite", "sqlite3", "duckdb"]
    private static let extraCodeExtensions: Set<String> = [
        "vue", "svelte", "astro", "dart", "zig", "ex", "exs", "erl", "hs", "scala", "clj", "groovy", "proto", "tf"
    ]

    static func symbol(for url: URL, isDirectory: Bool? = nil, fileManager: FileManager = .default) -> String {
        let ext = url.pathExtension.lowercased()
        let dir: Bool
        if let isDirectory {
            dir = isDirectory
        } else {
            var flag: ObjCBool = false
            dir = fileManager.fileExists(atPath: url.path, isDirectory: &flag)
                && flag.boolValue && !packageExtensions.contains(ext)
        }
        if dir { return "folder" }

        let name = url.lastPathComponent
        if markdownExtensions.contains(ext) { return "doc.text" }
        if ext == "pdf" { return "doc.text.image" }
        if wordExtensions.contains(ext) { return "doc.richtext" }
        if excelExtensions.contains(ext) { return "tablecells" }
        if pptExtensions.contains(ext) { return "play.rectangle" }
        if plainTextExtensions.contains(ext) { return "doc.plaintext" }
        if shellExtensions.contains(ext) || shellNames.contains(name) { return "terminal" }
        if configExtensions.contains(ext) { return "curlybraces" }
        if htmlExtensions.contains(ext) { return "globe" }
        if imageExtensions.contains(ext) { return "photo" }
        if videoExtensions.contains(ext) { return "film" }
        if audioExtensions.contains(ext) { return "waveform" }
        if archiveExtensions.contains(ext) { return "doc.zipper" }
        if dbExtensions.contains(ext) { return "cylinder" }
        if ext == "app" { return "macwindow" }
        if FileLanguage.forFile(url) != nil || name == "Dockerfile" || extraCodeExtensions.contains(ext) {
            return "chevron.left.forwardslash.chevron.right"
        }
        return "doc"
    }

    private struct ImageCacheKey: Hashable {
        let symbol: String
        let pointSizeTenths: Int
    }

    private final class ImageCache: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [ImageCacheKey: NSImage] = [:]

        func image(symbol: String, pointSize: CGFloat) -> NSImage? {
            let key = ImageCacheKey(symbol: symbol, pointSizeTenths: Int((pointSize * 10).rounded()))
            lock.lock()
            if let hit = map[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [PathSlugStyle.text]))
            guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return nil }
            lock.lock()
            if map.count >= 256 { map.removeAll(keepingCapacity: true) }
            map[key] = img
            lock.unlock()
            return img
        }
    }

    private static let imageCache = ImageCache()

    static func image(symbol: String, pointSize: CGFloat = 10.5) -> NSImage? {
        imageCache.image(symbol: symbol, pointSize: pointSize)
    }
}

/// 会话正文与用户气泡内路径小标签的前置图标占位附件；底框由 LayoutManager 统一绘制。
final class PathSlugIconAttachment: NSTextAttachment {
    let symbol: String

    init(symbol: String, font: NSFont) {
        self.symbol = symbol
        super.init(data: nil, ofType: nil)
        attachmentCell = PathSlugIconCell(symbol: symbol, font: font)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class PathSlugIconCell: NSTextAttachmentCell {
    private let symbol: String
    private let baseFont: NSFont

    init(symbol: String, font: NSFont) {
        self.symbol = symbol
        self.baseFont = font
        super.init()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // 交还给 NSTextView 的 .link 点击处理
    override func wantsToTrackMouse() -> Bool { false }

    override func cellSize() -> NSSize {
        let h = baseFont.ascender - baseFont.descender
        return NSSize(width: PathSlugStyle.leftPad + PathSlugStyle.iconWidth + PathSlugStyle.iconGap, height: ceil(h))
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: baseFont.descender)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let pointSize = max(9.5, round(baseFont.pointSize * 0.78 * 2) / 2)
        guard let icon = PathSlugIcon.image(symbol: symbol, pointSize: pointSize) else { return }
        let size = icon.size
        icon.draw(in: NSRect(
            x: cellFrame.minX + PathSlugStyle.leftPad + (PathSlugStyle.iconWidth - size.width) / 2,
            y: cellFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        ))
    }
}

/// 扫描自然文本里真实存在的绝对路径与 `~/` 路径，支持紧贴中文无空格的情况。
enum PathSlugScanner {
    struct Match: Equatable {
        let range: NSRange
        let text: String
        let url: URL
    }

    static let trailingPunctuation: Set<Character> = [
        ",", ".", ";", ":", ")", "]", "，", "。", "；", "：", "）", "、", "！", "？"
    ]
    private static let internalCuts: Set<Character> = [
        ",", ";", "，", "。", "；", "：", "、", "！", "？", "·", "—"
    ]
    private static let hardDelimiters: Set<unichar> = Set(
        "\"'`<>()[]{}（）【】「」『』《》“”‘’".utf16
    )

    static func resolve(_ word: String, fileManager: FileManager = .default) -> URL? {
        guard word.hasPrefix("/") || word.hasPrefix("~/"), word.count > 1, word.count <= 1024,
              !word.contains(where: \.isNewline) else { return nil }
        let url = URL(fileURLWithPath: (word as NSString).expandingTildeInPath).standardizedFileURL
        guard url.path != "/", fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func matches(in text: String, excluding taken: [NSRange] = [],
                        fileManager: FileManager = .default) -> [Match] {
        let ns = text as NSString
        let n = ns.length
        var out: [Match] = []
        var i = 0
        while i < n {
            if let hit = taken.first(where: { NSLocationInRange(i, $0) }) {
                i = max(i + 1, NSMaxRange(hit))
                continue
            }
            let c = ns.character(at: i)
            let isRoot = c == 0x2F
            let isTilde = c == 0x7E && i + 1 < n && ns.character(at: i + 1) == 0x2F
            guard isRoot || isTilde else { i += 1; continue }
            if i > 0, isPrecedingPathChar(ns.character(at: i - 1)) {
                i += 1
                continue
            }
            var runEnd = i
            while runEnd < n {
                if taken.contains(where: { $0.location == runEnd }) { break }
                let ch = ns.character(at: runEnd)
                if isWhitespace(ch) || ch == 0xFFFC || hardDelimiters.contains(ch) { break }
                runEnd += 1
            }
            let raw = ns.substring(with: NSRange(location: i, length: runEnd - i))
            if let resolved = resolveLongestPrefix(raw, fileManager: fileManager) {
                let range = NSRange(location: i, length: resolved.length)
                out.append(Match(range: range, text: ns.substring(with: range), url: resolved.url))
                i += resolved.length
            } else {
                i += 1
            }
        }
        return out
    }

    private static func resolveLongestPrefix(_ raw: String, fileManager: FileManager) -> (length: Int, url: URL)? {
        let trimmed = trimTrailing(raw)
        guard !trimmed.isEmpty else { return nil }
        if let url = resolve(trimmed, fileManager: fileManager) {
            return ((trimmed as NSString).length, url)
        }
        let ns = trimmed as NSString
        let n = ns.length
        let firstSlash = trimmed.hasPrefix("~/") ? 1 : 0
        var cuts: [Int] = []
        var idx = firstSlash + 1
        while idx < n {
            let prev = ns.character(at: idx - 1)
            let curr = ns.character(at: idx)
            let range = ns.rangeOfComposedCharacterSequence(at: idx)
            if let scalar = Unicode.Scalar(curr), internalCuts.contains(Character(scalar)) {
                cuts.append(idx)
            } else if prev < 128, curr >= 128, prev != 0x2F {
                cuts.append(idx)
            }
            idx = NSMaxRange(range)
        }
        for cut in cuts.reversed() {
            let prefix = trimTrailing(ns.substring(to: cut))
            let len = (prefix as NSString).length
            guard len > firstSlash + 1 else { continue }
            if let url = resolve(prefix, fileManager: fileManager) {
                return (len, url)
            }
        }
        // 纯中文文件/目录名后紧跟中文正文时，仅在父目录存在的情况下逐字回退匹配
        if let last = trimmed.last, !last.isASCII,
           let slash = trimmed.lastIndex(of: "/"), slash > trimmed.startIndex {
            let parent = String(trimmed[...slash])
            let minEnd = trimmed.index(after: slash)
            if resolve(parent, fileManager: fileManager) != nil {
                var end = trimmed.endIndex
                for _ in 0..<64 {
                    guard end > minEnd else { break }
                    let prevIdx = trimmed.index(before: end)
                    guard prevIdx > minEnd, !trimmed[prevIdx].isASCII else { break }
                    end = prevIdx
                    let candidate = trimTrailing(String(trimmed[..<end]))
                    if let url = resolve(candidate, fileManager: fileManager) {
                        return ((candidate as NSString).length, url)
                    }
                }
            }
        }
        return nil
    }

    private static func trimTrailing(_ s: String) -> String {
        var out = s
        while let last = out.last, trailingPunctuation.contains(last) { out.removeLast() }
        return out
    }

    private static func isPrecedingPathChar(_ c: unichar) -> Bool {
        if (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) { return true }
        return c == 0x5F || c == 0x2E || c == 0x2D || c == 0x3A || c == 0x2F || c == 0x7E
    }

    private static func isWhitespace(_ c: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
}

/// 行内代码是不是盘上真有的文件:流式每来一段都要重核一遍,结果按「目录 + 文字」缓存一小会儿
/// (找到的留 30 秒,找不到的 3 秒后再试,这一轮里刚写出来的文件也能很快变成小标签)。
@MainActor
enum PathSlugResolver {
    private static var cache: [String: (url: URL?, checked: Date)] = [:]

    static func resolve(_ code: String, router: TranscriptLinkRouter) -> URL? {
        let key = router.baseDirectories.map(\.path).joined(separator: "\u{1F}") + "\n" + code
        let now = Date()
        if let hit = cache[key], now.timeIntervalSince(hit.checked) < (hit.url == nil ? 3 : 30) { return hit.url }
        var url: URL?
        switch TranscriptLinkRouter.target(forInlineCode: code, bases: router.baseDirectories) {
        case .file(let file)?, .web(let file)?: url = file
        default: url = nil
        }
        if cache.count > 4000 { cache.removeAll() }
        cache[key] = (url, now)
        return url
    }
}
