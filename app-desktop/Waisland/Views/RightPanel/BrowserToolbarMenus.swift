import AppKit
import CEFBridge
import Combine

/// 浏览器工具栏右端「历史记录」「下载」两个下拉,沿用全应用统一的 FloatingMenu
@MainActor
enum BrowserToolbarMenus {
    private static let historyShown = 20
    private static let titleLimit = 42
    private static let finderIcon = NSImage(systemSymbolName: "finder", accessibilityDescription: "在访达中显示")
        ?? NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app")
    /// 下载菜单开着时跟着下载列表刷新,菜单收起即停
    private static var liveDownloads: AnyCancellable?

    static func present(_ items: [DeskMenuItem], from button: WaiIconButton) {
        present(items, from: button, onClose: nil)
    }

    static func presentDownloads(session: BrowserSession, from button: WaiIconButton) {
        let token = present(downloadItems(session: session, downloads: .shared), from: button) { liveDownloads = nil }
        liveDownloads = BrowserDownloads.shared.$items.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak session] _ in
                guard let session else { return }
                FloatingMenu.update(downloadItems(session: session, downloads: .shared), token: token)
            }
    }

    @discardableResult
    private static func present(_ items: [DeskMenuItem], from button: WaiIconButton,
                                onClose: (() -> Void)?) -> UUID {
        guard let window = button.window else { return UUID() }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        button.isActive = true
        return FloatingMenu.present(items, anchor: anchor, host: window) { [weak button] in
            button?.isActive = false
            onClose?()
        }
    }

    static func historyItems(session: BrowserSession) -> [DeskMenuItem] {
        let history = BrowserHistory.shared
        var items: [DeskMenuItem] = [.header("历史记录")]
        guard !history.entries.isEmpty else {
            items.append(DeskMenuItem(title: "还没有访问过网页", icon: "") {})
            return items
        }
        for entry in history.entries.prefix(historyShown) {
            let url = entry.url
            let title = entry.title.flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? url.absoluteString
            items.append(DeskMenuItem(title: clipped(title), icon: url.isFileURL ? "doc" : "globe") { [weak session] in
                session?.userInput()
                session?.load(url)
            })
        }
        items.append(DeskMenuItem(title: "清除历史记录", icon: "trash", destructive: true, separatorBefore: true) {
            history.clear()
        })
        return items
    }

    static func downloadItems(session: BrowserSession, downloads: BrowserDownloads) -> [DeskMenuItem] {
        var items: [DeskMenuItem] = [.header("下载")]
        if downloads.items.isEmpty {
            items.append(DeskMenuItem(title: "这次启动后还没有下载", icon: "") {})
        }
        for download in downloads.items {
            let path = download.path
            let filename = (path as NSString).lastPathComponent
            let name = download.isComplete ? filename : clipped(filename)
            if download.isComplete {
                let finder = DeskMenuItem.HoverAction(icon: finderIcon, title: "在访达中显示") { [weak session] in
                    session?.revealDownload(path, inFinder: true)
                }
                items.append(DeskMenuItem(title: name, icon: "checkmark.circle", hoverAction: finder) { [weak session] in
                    session?.revealDownload(path)
                })
            } else if download.isCanceled {
                let url = URL(string: download.url)
                items.append(DeskMenuItem(title: "\(name)，点按重新下载", icon: "arrow.clockwise") { [weak session] in
                    if let url { session?.startDownload(url) }
                })
            } else {
                let id = download.identifier
                items.append(DeskMenuItem(title: "\(name)，\(progress(download))，点按取消", icon: "xmark.circle") {
                    WAICEFBrowser.cancelDownload(id)
                })
            }
        }
        items.append(DeskMenuItem(title: "打开下载文件夹", icon: "folder", separatorBefore: true) { [weak session] in
            guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
            session?.openInFileManager?(folder)
        })
        if downloads.items.contains(where: { $0.isComplete || $0.isCanceled }) {
            items.append(DeskMenuItem(title: "清除已结束的下载", icon: "xmark.circle") { downloads.clearFinished() })
        }
        return items
    }

    private static func progress(_ d: WAICEFDownload) -> String {
        guard d.totalBytes > 0 else {
            return "已下载 " + ByteCountFormatter.string(fromByteCount: d.receivedBytes, countStyle: .file)
        }
        return "\(Int(Double(d.receivedBytes) / Double(d.totalBytes) * 100))%"
    }

    private static func clipped(_ text: String) -> String {
        text.count > titleLimit ? String(text.prefix(titleLimit - 1)) + "…" : text
    }
}
