import AppKit
import CEFBridge

/// 内置浏览器的右键菜单:按点中的内容给不同的项
extension BrowserSession {
    func showContextMenu(_ menu: WAICEFContextMenu) {
        guard let browser, let window = browser.hostView.window else { return }
        FloatingMenu.present(contextItems(menu, browser: browser),
                             anchor: NSRect(origin: ContextMenuRouter.takePressPoint(), size: .zero), host: window)
    }

    private func contextItems(_ menu: WAICEFContextMenu, browser: WAICEFBrowser) -> [DeskMenuItem] {
        let items = contentItems(menu, browser: browser)
        guard let image = menu.imageURL else { return items }
        return items + [DeskMenuItem(title: "复制图像", icon: "photo.on.rectangle", separatorBefore: !items.isEmpty) {
            Self.copyImage(image, browser: browser)
        }]
    }

    /// 剪贴板里只放图片:带上网址文字的话,输入框会把它当文字粘贴
    private static func copyImage(_ url: String, browser: WAICEFBrowser) {
        browser.fetchImagePNG(url) { png in
            guard let png else { return NSSound.beep() }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(png, forType: .png)
        }
    }

    private func contentItems(_ menu: WAICEFContextMenu, browser: WAICEFBrowser) -> [DeskMenuItem] {
        if menu.isEditable { return editItems(menu, browser: browser) }
        let link = menu.linkURL.flatMap(URL.init(string:))
        if !menu.selectionText.isEmpty {
            guard let link else { return selectionItems(browser: browser) }
            var items = linkItems(link)
            items.append(DeskMenuItem(title: "复制", icon: "doc.on.doc", separatorBefore: true) { browser.copySelection() })
            return items
        }
        if let link { return linkItems(link) }
        return pageItems()
    }

    private func editItems(_ menu: WAICEFContextMenu, browser: WAICEFBrowser) -> [DeskMenuItem] {
        var edits: [DeskMenuItem] = []
        if menu.canCut { edits.append(DeskMenuItem(title: "剪切", icon: "scissors") { browser.cutSelection() }) }
        if menu.canCopy { edits.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") { browser.copySelection() }) }
        if menu.canPaste { edits.append(DeskMenuItem(title: "粘贴", icon: "doc.on.clipboard") { browser.pasteClipboard() }) }
        guard menu.canSelectAll else { return edits }
        return edits + [DeskMenuItem(title: "全选", icon: "selection.pin.in.out", separatorBefore: !edits.isEmpty) {
            browser.selectAllContent()
        }]
    }

    private func selectionItems(browser: WAICEFBrowser) -> [DeskMenuItem] {
        var items: [DeskMenuItem] = []
        if let surface = replySurface, reply.anchor != nil {
            items.append(DeskMenuItem(title: "引用", icon: "text.quote") { [reply, replySource] in
                reply.open(target: PageReply.defaultTarget(surface), source: replySource)
            })
        }
        items.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") { browser.copySelection() })
        return items
    }

    private func linkItems(_ url: URL) -> [DeskMenuItem] {
        var items: [DeskMenuItem] = []
        if let openLinkInNewTab {
            items.append(DeskMenuItem(title: "在新标签页打开", icon: "plus.square.on.square") { openLinkInNewTab(url) })
        }
        items.append(contentsOf: [
            DeskMenuItem(title: "打开链接", icon: "arrow.up.right.square") { [weak self] in self?.userInput(); self?.load(url) },
            DeskMenuItem(title: "在默认浏览器打开", icon: "globe") { NSWorkspace.shared.open(url) },
            DeskMenuItem(title: "复制链接", icon: "link") { ContextMenuRouter.copyToPasteboard(url.absoluteString) },
            DeskMenuItem(title: "下载链接", icon: "arrow.down.circle") { [weak self] in self?.startDownload(url) },
        ])
        return items
    }

    private func pageItems() -> [DeskMenuItem] {
        var items: [DeskMenuItem] = []
        if canGoBack {
            items.append(DeskMenuItem(title: "后退", icon: "chevron.left") { [weak self] in self?.goBack() })
        }
        if canGoForward {
            items.append(DeskMenuItem(title: "前进", icon: "chevron.right") { [weak self] in self?.goForward() })
        }
        items.append(DeskMenuItem(title: "刷新", icon: "arrow.clockwise") { [weak self] in self?.reloadOrStop() })
        guard let url = displayedURL else { return items }
        items.append(DeskMenuItem(title: "复制网址", icon: "link", separatorBefore: true) {
            ContextMenuRouter.copyToPasteboard(url.absoluteString)
        })
        items.append(DeskMenuItem(title: "在默认浏览器打开", icon: "globe") { NSWorkspace.shared.open(url) })
        return items
    }
}
