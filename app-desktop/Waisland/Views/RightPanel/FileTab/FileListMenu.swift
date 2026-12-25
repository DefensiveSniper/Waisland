import AppKit

/// 文件列表的三种右键菜单：空白处、文件夹、文件。
@MainActor
enum FileListMenu {
    /// 空白处；这一层读不出来时只留「刷新」。
    static func blank(session: FileTabSession, readable: Bool) -> [DeskMenuItem] {
        let refresh = DeskMenuItem(title: "刷新", icon: "arrow.clockwise", separatorBefore: readable) {
            session.refresh()
        }
        guard readable else { return [refresh] }
        return [openTerminal(session.folder, session: session)]
            + creating(in: session.folder, session: session) + [refresh]
    }

    static func folder(_ url: URL, session: FileTabSession) -> [DeskMenuItem] {
        var items = [
            DeskMenuItem(title: "进入文件夹", icon: "arrow.turn.down.right") { session.navigate(to: url) },
            openInTab(url, inheritTree: false, session: session),
            sendToWAI(url, session: session),
            openTerminal(url, session: session),
            revealInFinder(url),
        ]
        items += creating(in: url, session: session)
        items += editing(url, session: session)
        return items
    }

    static func file(_ url: URL, session: FileTabSession) -> [DeskMenuItem] {
        [
            openInTab(url, inheritTree: true, session: session),
            sendToWAI(url, session: session),
            DeskMenuItem(title: "用其它应用打开", icon: "arrow.up.forward.app") { NSWorkspace.shared.open(url) },
            revealInFinder(url),
        ] + editing(url, session: session)
    }

    private static func openTerminal(_ folder: URL, session: FileTabSession) -> DeskMenuItem {
        DeskMenuItem(title: "在此打开终端", icon: "terminal") { session.openTerminal?(folder) }
    }

    private static func creating(in parent: URL, session: FileTabSession) -> [DeskMenuItem] {
        [
            DeskMenuItem(title: "新建文件", icon: "doc.badge.plus", separatorBefore: true) {
                session.beginCreate(folder: false, in: parent)
            },
            DeskMenuItem(title: "新建文件夹", icon: "folder.badge.plus") { session.beginCreate(folder: true, in: parent) },
        ]
    }

    private static func openInTab(_ url: URL, inheritTree: Bool, session: FileTabSession) -> DeskMenuItem {
        DeskMenuItem(title: "在新标签页打开", icon: "plus.square.on.square") {
            session.openInNewTab?(url, true, inheritTree ? session.treeState : nil)
        }
    }

    private static func sendToWAI(_ url: URL, session: FileTabSession) -> DeskMenuItem {
        DeskMenuItem(title: "发送给 WAI", icon: "paperplane") { session.sendToWAI?(url) }
    }

    private static func revealInFinder(_ url: URL) -> DeskMenuItem {
        DeskMenuItem(title: "在访达中显示", icon: "folder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private static func editing(_ url: URL, session: FileTabSession) -> [DeskMenuItem] {
        [
            DeskMenuItem(title: "重命名", icon: "pencil", separatorBefore: true) { session.beginRename(url) },
            DeskMenuItem(title: "拷贝路径", icon: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path, forType: .string)
            },
            DeskMenuItem(title: "移到废纸篓", icon: "trash", destructive: true, separatorBefore: true) {
                session.moveToTrash(url)
            },
        ]
    }
}

/// 列表行内联命名输入框：出现后自动聚焦并选中主文件名，回车确认、Esc 取消、点到框外自动提交。
@MainActor
final class NamingTextField: NSTextField, NSTextFieldDelegate {
    weak var session: FileTabSession?
    var selectsStem = true
    private var clickMonitor: Any?
    private var cancelled = false

    init(session: FileTabSession, selectsStem: Bool) {
        self.session = session
        self.selectsStem = selectsStem
        super.init(frame: .zero)
        stringValue = session.namingDraft
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = .systemFont(ofSize: 12)
        textColor = .white
        usesSingleLineMode = true
        maximumNumberOfLines = 1
        lineBreakMode = .byClipping
        cell?.isScrollable = true
        cell?.wraps = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopWatchingClicks()
        guard window != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, !self.isInside(event) { self.window?.makeFirstResponder(nil) }
            return event
        }
        DispatchQueue.main.async { [weak self] in self?.focusAndSelect() }
    }

    func stopWatchingClicks() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    private func isInside(_ event: NSEvent) -> Bool {
        event.window === window && bounds.contains(convert(event.locationInWindow, from: nil))
    }

    private func focusAndSelect() {
        guard let window, window.makeFirstResponder(self), let editor = currentEditor() else { return }
        let text = stringValue as NSString
        let length = selectsStem ? (text.deletingPathExtension as NSString).length : text.length
        editor.selectedRange = NSRange(location: 0, length: length)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView else { return }
        session?.namingTextDidChange(editor.string)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            session?.commitNaming(leaving: false)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelled = true
            session?.cancelNaming()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard !cancelled, let session else { return }
        Task { @MainActor [session] in session.commitNaming(leaving: true) }
    }

    deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    }
}
