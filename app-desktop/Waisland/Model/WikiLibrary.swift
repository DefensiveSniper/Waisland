import Foundation

/// 知识库里的一页:列表与阅读区要的东西在扫描时就算好(扫描在后台线程)。
struct WikiPageInfo: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case project, topic, source, you

        var folder: String {
            switch self {
            case .project: return "projects"
            case .topic: return "topics"
            case .source: return "sources"
            case .you: return "you"
            }
        }

        var label: String {
            switch self {
            case .project: return "项目"
            case .topic: return "主题"
            case .source: return "资料"
            case .you: return "关于你"
            }
        }
    }

    /// 相对 `wiki/` 的路径、不带扩展名,和页面互链 `[[topics/colab-cli]]` 同一个写法
    let id: String
    let kind: Kind
    let title: String
    let summary: String
    let questions: [String]
    let updated: Date
    let url: URL
    /// 搜索比对用:标题、摘要、别名、关键词、能回答的问题,已转小写
    let searchText: String
}

/// 只读知识库目录(`~/.wai/evolve/wiki/wiki`):写入仍然只走投稿队列。
enum WikiLibrary {
    enum Order: String, CaseIterable, Hashable, Sendable {
        case recent, oldest, title

        var label: String {
            switch self {
            case .recent: return "最近更新"
            case .oldest: return "最早更新"
            case .title: return "按标题"
            }
        }
    }

    // MARK: - 扫描

    /// `root` 是知识库根目录。`_overview` 这类程序生成的概览页不列。
    static func scan(root: URL, fileManager: FileManager = .default) -> [WikiPageInfo] {
        let wiki = root.appendingPathComponent("wiki", isDirectory: true)
        var pages: [WikiPageInfo] = []
        for kind in WikiPageInfo.Kind.allCases {
            let folder = wiki.appendingPathComponent(kind.folder, isDirectory: true)
            let files = (try? fileManager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
            for file in files where file.pathExtension == "md" && !file.lastPathComponent.hasPrefix("_") {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                pages.append(page(text: text, kind: kind, url: file, modified: modified))
            }
        }
        return pages
    }

    static func page(text: String, kind: WikiPageInfo.Kind, url: URL, modified: Date) -> WikiPageInfo {
        let slug = url.deletingPathExtension().lastPathComponent
        let split = MarkdownFrontMatter.split(text)
        func field(_ key: String) -> String { split?.fields.first { $0.key == key }?.value ?? "" }
        var title = field("title")
        if title.isEmpty { title = heading(in: split?.body ?? text) ?? slug }
        // 「关于你」几页的大标题都带这个前缀,分类已经说了
        if kind == .you, title.hasPrefix("关于你：") { title = String(title.dropFirst(4)) }
        let questions = questionList(field("questions"))
        let search = [title, field("summary"), field("aliases"), field("keywords"), questions.joined(separator: " ")]
            .joined(separator: "\n").lowercased()
        return WikiPageInfo(id: "\(kind.folder)/\(slug)", kind: kind, title: title, summary: field("summary"),
                            questions: questions, updated: date(field("updated")) ?? modified, url: url,
                            searchText: search)
    }

    private static func date(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }

    private static func heading(in body: String) -> String? {
        body.split(separator: "\n", omittingEmptySubsequences: true).first { $0.hasPrefix("# ") }
            .map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
    }

    /// `[问题一, 问题二]` 拆成一条条问题。问题句子里的逗号也被当成了分隔符,
    /// 没以问号收尾的片段和下一段拼回一句。
    static func questionList(_ raw: String) -> [String] {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("["), text.hasSuffix("]") else { return text.isEmpty ? [] : [text] }
        text = String(text.dropFirst().dropLast())
        var result: [String] = []
        var pending = ""
        for piece in text.components(separatedBy: ",") {
            var part = piece.trimmingCharacters(in: .whitespaces)
            if part.count >= 2, let quote = part.first, quote == part.last, quote == "\"" || quote == "'" {
                part = String(part.dropFirst().dropLast())
            }
            guard !part.isEmpty else { continue }
            pending = pending.isEmpty ? part : pending + "，" + part
            if part.hasSuffix("？") || part.hasSuffix("?") {
                result.append(pending)
                pending = ""
            }
        }
        if !pending.isEmpty { result.append(pending) }
        return result
    }

    // MARK: - 筛选与排序

    static func visible(_ pages: [WikiPageInfo], kind: WikiPageInfo.Kind?, query: String,
                        order: Order) -> [WikiPageInfo] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let matched = pages.filter { page in
            (kind == nil || page.kind == kind) && terms.allSatisfy { page.searchText.contains($0) }
        }
        switch order {
        case .recent:
            return matched.sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
        case .oldest:
            return matched.sorted { $0.updated != $1.updated ? $0.updated < $1.updated : $0.id < $1.id }
        case .title:
            let locale = Locale(identifier: "zh_Hans")
            return matched.sorted {
                $0.title.compare($1.title, options: [.caseInsensitive, .numeric], locale: locale) == .orderedAscending
            }
        }
    }

    // MARK: - 正文

    /// 阅读区的 Markdown:去掉文件头和与标题重复的大标题,页面互链换成可点的链接。
    static func readerBody(_ text: String, page: WikiPageInfo, titles: [String: String]) -> String {
        var lines = (MarkdownFrontMatter.split(text)?.body ?? text).components(separatedBy: "\n")
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        if lines.first?.hasPrefix("# ") == true { lines.removeFirst() }
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        // 「关于你」开头那句「只读视图」,阅读区的说明行已经写了
        if page.kind == .you {
            while lines.first?.hasPrefix(">") == true { lines.removeFirst() }
            while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        }
        return linked(lines.joined(separator: "\n"), titles: titles)
    }

    /// `[[topics/x]]` 换成带标题的链接;代码块与行内代码里的不动,找不到的那页只留文字。
    static func linked(_ markdown: String, titles: [String: String]) -> String {
        var inFence = false
        return markdown.components(separatedBy: "\n").map { line -> String in
            let bare = line.trimmingCharacters(in: .whitespaces)
            if bare.hasPrefix("```") || bare.hasPrefix("~~~") {
                inFence.toggle()
                return line
            }
            guard !inFence, line.contains("[[") else { return line }
            return line.components(separatedBy: "`").enumerated()
                .map { $0.offset % 2 == 0 ? linkedSpan($0.element, titles: titles) : $0.element }
                .joined(separator: "`")
        }.joined(separator: "\n")
    }

    private static let wikiLink = try? NSRegularExpression(pattern: #"\[\[([^\[\]]+)\]\]"#)

    private static func linkedSpan(_ text: String, titles: [String: String]) -> String {
        guard let wikiLink else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in wikiLink.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let target = pageID(fromReference: source.substring(with: match.range(at: 1)))
            if let title = titles[target] {
                let label = title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
                result += "[\(label)](\(linkString(for: target)))"
            } else {
                // 概览页不在列表里(程序生成的目录),写成一句话,不露文件名
                result += target.hasSuffix("_overview") ? "本类概览"
                    : target.split(separator: "/").last.map(String.init) ?? target
            }
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
    }

    private static func pageID(fromReference reference: String) -> String {
        var id = reference.split(separator: "|").first.map(String.init) ?? reference
        id = id.split(separator: "#").first.map(String.init) ?? id
        id = id.trimmingCharacters(in: .whitespaces)
        if id.hasPrefix("wiki/") { id.removeFirst(5) }
        if id.hasSuffix(".md") { id.removeLast(3) }
        return id
    }

    // MARK: - 页面互链

    private static let linkScheme = "wai-wiki"
    /// 只留 ASCII:链接写进 Markdown,中文和括号都要转义
    private static let linkAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-_.~")

    static func linkString(for id: String) -> String {
        "\(linkScheme)://page/" + (id.addingPercentEncoding(withAllowedCharacters: linkAllowed) ?? id)
    }

    /// 点到的链接是知识库的另一页时返回页面 id
    static func pageID(fromLink link: Any) -> String? {
        let url = link as? URL ?? (link as? String).flatMap(URL.init(string:))
        guard let url, url.scheme == linkScheme, url.host == "page" else { return nil }
        let id = String(url.path.drop { $0 == "/" })
        return id.isEmpty ? nil : id
    }

    // MARK: - 时间

    /// 「今天 13:35」「昨天 16:17」「11 月 19 日」,跨年带年份
    static func dateText(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return "今天 \(clock)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天 \(clock)"
        }
        let day = "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日"
        return calendar.component(.year, from: now) == parts.year ? day : "\(parts.year ?? 0) 年 \(day)"
    }
}

/// 知识库页的状态:跟着主窗口常驻,切走再切回来还停在原来的分类、顺序和那一页。
@MainActor
final class WikiLibraryModel: ObservableObject {
    /// nil 表示全部
    @Published var kind: WikiPageInfo.Kind? { didSet { if kind != oldValue { refilter() } } }
    @Published var order: WikiLibrary.Order = .recent { didSet { if order != oldValue { refilter() } } }
    @Published var query = "" { didSet { if query != oldValue { refilter() } } }
    @Published private(set) var pages: [WikiPageInfo] = []
    @Published private(set) var visible: [WikiPageInfo] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var markdown = ""
    @Published private(set) var loaded = false
    /// 扫描时缓存最近更新时间，避免视图每次重算遍历全表
    @Published private(set) var latestUpdated: Date?
    /// 从正文的互链跳过来时加一:列表滚到那一行
    @Published private(set) var revealToken = 0

    var root = URL(fileURLWithPath: WikiBridge.root, isDirectory: true)
    private var reload: Task<Void, Never>?
    private var markdownTask: Task<Void, Never>?
    private var markdownToken = 0
    private var titlesByID: [String: String] = [:]
    private var syncMarkdown = false

    var selected: WikiPageInfo? { pages.first { $0.id == selectedID } }

    func count(of kind: WikiPageInfo.Kind?) -> Int {
        kind.map { k in pages.lazy.filter { $0.kind == k }.count } ?? pages.count
    }

    /// 后台重读目录;连着来的几次只算最后一次
    func refresh() {
        syncMarkdown = false
        reload?.cancel()
        let root = root
        reload = Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) { WikiLibrary.scan(root: root) }.value
            guard !Task.isCancelled else { return }
            self?.apply(scanned, sync: false)
        }
    }

    /// 离屏出图用:当场读完
    func refreshNow() {
        syncMarkdown = true
        apply(WikiLibrary.scan(root: root), sync: true)
    }

    func select(_ id: String) {
        guard id != selectedID else { return }
        selectedID = id
        loadMarkdown(sync: syncMarkdown)
    }

    /// 正文里点到另一页:当前分类或搜索里没有它就退回全部
    func open(_ id: String) {
        guard pages.contains(where: { $0.id == id }) else { return }
        if !visible.contains(where: { $0.id == id }) {
            query = ""
            kind = nil
        }
        select(id)
        revealToken += 1
    }

    private func apply(_ scanned: [WikiPageInfo], sync: Bool) {
        let before = selected
        pages = scanned
        latestUpdated = scanned.map(\.updated).max()
        titlesByID = Dictionary(scanned.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        loaded = true
        refilter(sync: sync)
        if let after = selected, after != before { loadMarkdown(sync: sync) }
    }

    /// 选中的那页被筛掉时改选新列表的第一页;一页都没有时阅读区留着原来那页
    private func refilter(sync: Bool? = nil) {
        visible = WikiLibrary.visible(pages, kind: kind, query: query, order: order)
        guard !visible.isEmpty, !visible.contains(where: { $0.id == selectedID }) else { return }
        selectedID = visible[0].id
        loadMarkdown(sync: sync ?? syncMarkdown)
    }

    private func loadMarkdown(sync: Bool) {
        markdownTask?.cancel()
        markdownTask = nil
        markdownToken &+= 1
        let token = markdownToken
        guard let page = selected else {
            markdown = ""
            return
        }
        let titles = titlesByID
        if sync {
            guard let text = try? String(contentsOf: page.url, encoding: .utf8) else {
                markdown = ""
                return
            }
            markdown = WikiLibrary.readerBody(text, page: page, titles: titles)
            return
        }
        markdownTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> String? in
                guard !Task.isCancelled,
                      let text = try? String(contentsOf: page.url, encoding: .utf8),
                      !Task.isCancelled else { return nil }
                return WikiLibrary.readerBody(text, page: page, titles: titles)
            }
            let rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, self.markdownToken == token else { return }
            self.markdown = rendered ?? ""
            self.markdownTask = nil
        }
    }
}
