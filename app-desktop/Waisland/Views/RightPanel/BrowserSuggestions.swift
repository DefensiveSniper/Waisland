import AppKit

/// 历史项持有原地址，在线建议只能生成搜索请求，不能让远端返回值直接导航。
enum BrowserSuggestion: Equatable {
    case history(BrowserHistory.Entry)
    case search(String)

    var url: URL? {
        switch self {
        case .history(let entry): return entry.url
        case .search(let text): return BrowserAddress.searchURL(text)
        }
    }

    static func local(_ text: String, entries: [BrowserHistory.Entry]) -> [BrowserSuggestion] {
        entries.lazy.filter { entry in
            entry.title?.localizedCaseInsensitiveContains(text) == true ||
                (entry.url.absoluteString.removingPercentEncoding ?? entry.url.absoluteString)
                    .localizedCaseInsensitiveContains(text)
        }.prefix(4).map(Self.history)
    }

    static func suggestions(_ data: Data, for text: String) -> [BrowserSuggestion] {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [Any],
              response.count > 1, response[0] as? String == text, let words = response[1] as? [String] else { return [] }
        var seen = Set([text.lowercased()])
        var items: [BrowserSuggestion] = []
        for word in words {
            let value = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.count <= 256, !value.contains(where: \.isNewline),
                  BrowserAddress.searchURL(value) != nil, seen.insert(value.lowercased()).inserted else { continue }
            items.append(.search(value))
            if items.count == 5 { break }
        }
        return items
    }

    private static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4
        return URLSession(configuration: config)
    }()

    static func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await client.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

@MainActor
final class BrowserSuggestionPanel: ComposerDroplistPanel, NSTableViewDataSource, NSTableViewDelegate {
    var onChoose: ((URL) -> Void)?
    private var request: Task<Void, Never>?
    private(set) var items: [BrowserSuggestion] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        configurePanel(columnID: "browserSuggestions", owner: self)
        selection = -1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func dismiss() {
        request?.cancel()
        request = nil
        cancelVisibleTooltips()
        items = []
        itemRows = []
        selection = -1
        hoveredItemIndex = nil
        isHidden = true
    }

    func update(_ input: String, history: [BrowserHistory.Entry],
                fetch: @escaping (URL) async throws -> Data = BrowserSuggestion.fetch) {
        dismiss()
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        append(BrowserSuggestion.local(text, entries: history))
        guard let url = BrowserAddress.suggestionURL(text) else { return }
        // 每次改写和收起都取消旧任务，迟到的网络结果不能重开列表或移动历史选项。
        request = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                let data = try await fetch(url)
                guard !Task.isCancelled else { return }
                self?.append(BrowserSuggestion.suggestions(data, for: text))
            } catch { return }
        }
    }

    private func append(_ entries: [BrowserSuggestion]) {
        guard !entries.isEmpty else { return }
        items += entries
        itemRows = items.indices.map { ($0, false) }
        isHidden = false
        reloadRows()
    }

    func place(below field: CGRect, in area: CGRect) {
        guard !isHidden else { return }
        let y = field.maxY + 4
        let h = CGFloat(items.count) * ComposerDroplistStyle.rowHeight + 2 * ComposerDroplistStyle.padding
        frame = CGRect(x: field.minX, y: y, width: field.width, height: max(0, min(h, area.height - y - 8)))
    }

    func handle(_ command: Selector) -> Bool {
        if command == #selector(NSResponder.cancelOperation(_:)), !isHidden || request != nil {
            dismiss()
            return true
        }
        guard !items.isEmpty else { return false }
        switch command {
        case #selector(NSResponder.moveDown(_:)):
            selection = selection == items.count - 1 ? -1 : selection + 1
        case #selector(NSResponder.moveUp(_:)):
            selection = selection < 0 ? items.count - 1 : selection - 1
        case #selector(NSResponder.insertNewline(_:)) where items.indices.contains(selection):
            choose(items[selection])
            return true
        default: return false
        }
        refreshRowHighlights()
        scrollSelectionIntoView()
        return true
    }

    private func choose(_ item: BrowserSuggestion) {
        guard let url = item.url else { return }
        dismiss()
        onChoose?(url)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { ComposerDroplistStyle.rowHeight }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("browserSuggestion")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? BrowserSuggestionCell ?? BrowserSuggestionCell()
        cell.identifier = id
        let item = items[row]
        cell.bindItem(index: row, onHover: { [weak self] inside in self?.updateHover(index: row, inside: inside) },
                      onCommit: { [weak self] in self?.choose(item) })
        cell.configure(item)
        cell.setVisualState(selected: selection == row, hovered: hoveredItemIndex == row,
                            palette: ComposerDroplistStyle.currentPalette())
        return cell
    }
}

private final class BrowserSuggestionCell: ComposerDroplistCell {
    private var helpText = ""

    func configure(_ item: BrowserSuggestion) {
        titleLabel.font = .systemFont(ofSize: 13)
        detailLabel.configureSingleLine()
        switch item {
        case .history(let entry):
            let address = BrowserAddress.displayString(for: entry.url)
            iconView.image = waiSymbolImage("clock.arrow.circlepath", pointSize: 13)
            titleLabel.stringValue = entry.title.flatMap { $0.isEmpty ? nil : $0 } ?? address
            detailLabel.stringValue = entry.url.host ?? "本地文件"
            helpText = address
        case .search(let text):
            iconView.image = waiSymbolImage("magnifyingglass", pointSize: 13)
            titleLabel.stringValue = text
            detailLabel.stringValue = ""
            helpText = "用 Google 搜索「\(text)」"
        }
        iconView.contentTintColor = RightPanelNSInk.icon
        needsLayout = true
    }

    override func mouseEntered(with event: NSEvent) {
        showTooltip(helpText)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let detail = detailLabel.stringValue.isEmpty ? 0 : min(ceil(detailLabel.fittedWidth), floor(w * 0.36))
        iconView.frame = CGRect(x: 9, y: 7, width: 16, height: 16)
        titleLabel.frame = CGRect(x: 33, y: floor((bounds.height - titleLabel.fittedHeight) / 2),
                                  width: max(1, w - detail - 53), height: titleLabel.fittedHeight)
        detailLabel.frame = CGRect(x: w - detail - 9, y: floor((bounds.height - detailLabel.fittedHeight) / 2),
                                   width: detail, height: detailLabel.fittedHeight)
    }
}
