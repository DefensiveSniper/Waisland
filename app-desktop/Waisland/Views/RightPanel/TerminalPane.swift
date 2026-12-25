import AppKit
import Combine
import SwiftTerm

/// 纯 AppKit 终端画布：直挂 session 持有的同一个 `TerminalView` 实例，不重建；
/// 右键「问 WAI」复用 `PageReplyOverlayNSView`，shell 退出时在底部显示重启/关闭条。
@MainActor
final class TerminalPaneNSView: FlippedNSView, RightPanelTabContentLifecycle {
    /// 终端文字离面板左右边缘的距离
    private static let horizontalPadding: CGFloat = 12
    let session: TerminalSession
    let model: RightPanelModel
    let tabID: RightPanelTab.ID
    weak var surface: SurfaceState?

    private let hostContainer = NSView()
    private let menuRegion = ContextMenuRegion.RegionView()
    private var replyOverlay: PageReplyOverlayNSView?
    private let exitBanner = TerminalExitBannerNSView()
    private var cancellables: Set<AnyCancellable> = []

    init(session: TerminalSession, model: RightPanelModel, tabID: RightPanelTab.ID, surface: SurfaceState?) {
        self.session = session
        self.model = model
        self.tabID = tabID
        self.surface = surface
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        hostContainer.wantsLayer = true
        hostContainer.clipsToBounds = true
        hostContainer.layer?.backgroundColor = RightPanelNSInk.panel.cgColor

        session.replySurface = surface
        addSubview(hostContainer)
        attachTerminalView()

        menuRegion.items = { [weak self] in
            guard let self else { return [] }
            var items: [DeskMenuItem] = []
            if let text = self.session.terminalView.getSelection()?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty, self.surface != nil {
                items.append(DeskMenuItem(title: "问 WAI", icon: "arrowshape.turn.up.left") { [weak session = self.session] in
                    session?.beginAskWAIWithSelection()
                })
            }
            if self.session.localShellDirectory != nil {
                items.append(DeskMenuItem(title: "在内置文件管理器中打开", icon: "folder") { [weak self] in
                    guard let self, let folder = self.session.localShellDirectory else { return }
                    self.model.openInFileManager(folder, from: self.tabID)
                })
            }
            items.append(DeskMenuItem(title: "清屏", icon: "trash") { [weak session = self.session] in
                session?.clearScreen()
            })
            return items
        }
        addSubview(menuRegion)
        ContextMenuRouter.register(menuRegion)

        if let surface {
            let overlay = PageReplyOverlayNSView(reply: session.reply,
                                                 source: { [weak session] in session?.replySourceLine() ?? "" },
                                                 surface: surface)
            addSubview(overlay)
            replyOverlay = overlay
        }

        exitBanner.onRestart = { [weak self] in
            guard let self else { return }
            self.session.restart()
            self.model.requestTerminalFocus(self.tabID)
        }
        exitBanner.onClose = { [weak self] in
            guard let self else { return }
            self.model.close(self.tabID)
        }
        addSubview(exitBanner)

        bindState()
        syncExitBanner()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func panelTabWillUnmount() {
        ContextMenuRouter.unregister(menuRegion)
    }

    deinit {
        let region = menuRegion
        Task { @MainActor in ContextMenuRouter.unregister(region) }
    }

    private func attachTerminalView() {
        let tv = session.terminalView
        if tv.superview !== hostContainer {
            tv.removeFromSuperview()
            tv.translatesAutoresizingMaskIntoConstraints = true
            tv.autoresizingMask = [.width, .height]
            if !hostContainer.bounds.isEmpty {
                tv.frame = hostContainer.bounds
            }
            hostContainer.addSubview(tv)
        }
    }

    private func bindState() {
        session.$isExited
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncExitBanner() }
            .store(in: &cancellables)
        session.$exitCode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncExitBanner() }
            .store(in: &cancellables)
        model.$pendingTerminalFocusID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.focusIfRequested() }
            .store(in: &cancellables)
    }

    private func syncExitBanner() {
        exitBanner.isHidden = !session.isExited
        if session.isExited {
            let msg = session.exitCode.map { "进程已退出（退出码 \($0)）" } ?? "进程已退出"
            exitBanner.setMessage(msg)
        }
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            focusIfRequested()
        }
    }

    private func focusIfRequested() {
        guard model.pendingTerminalFocusID == tabID, window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.model.pendingTerminalFocusID == self.tabID, let window = self.window else { return }
            self.model.pendingTerminalFocusID = nil
            if window.firstResponder !== self.session.terminalView {
                window.makeFirstResponder(self.session.terminalView)
            }
        }
    }

    override func layout() {
        super.layout()
        hostContainer.frame = bounds.insetBy(dx: Self.horizontalPadding, dy: 0)
        if !hostContainer.bounds.isEmpty, session.terminalView.frame != hostContainer.bounds {
            session.terminalView.frame = hostContainer.bounds
            session.terminalView.needsDisplay = true
        }
        menuRegion.frame = bounds
        replyOverlay?.frame = bounds
        if !exitBanner.isHidden {
            let bh: CGFloat = 46
            exitBanner.frame = NSRect(x: 0, y: bounds.height - bh, width: bounds.width, height: bh)
        }
    }
}

private final class TerminalExitBannerNSView: FlippedNSView {
    var onRestart: (() -> Void)?
    var onClose: (() -> Void)?

    private let topLine = WaiHairlineView(color: RightPanelNSInk.hairline)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let restartBtn = WaiOutlineButton(title: "重新启动")
    private let closeBtn = WaiOutlineButton(title: "关闭")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor

        icon.image = waiSymbolImage("terminal", pointSize: 12, weight: .medium)
        icon.contentTintColor = RightPanelNSInk.secondaryText
        icon.imageScaling = .scaleNone
        icon.imageAlignment = .alignCenter

        label.font = .systemFont(ofSize: 12)
        label.textColor = RightPanelNSInk.text
        label.configureSingleLine(truncation: .byTruncatingTail)

        restartBtn.action = { [weak self] in self?.onRestart?() }
        closeBtn.action = { [weak self] in self?.onClose?() }

        addSubview(topLine)
        addSubview(icon)
        addSubview(label)
        addSubview(restartBtn)
        addSubview(closeBtn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setMessage(_ text: String) {
        label.stringValue = text
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        topLine.frame = NSRect(x: 0, y: 0, width: w, height: 1)

        let closeW = closeBtn.intrinsicContentSize.width
        let restartW = restartBtn.intrinsicContentSize.width
        let btnY = floor((h - 30) / 2)
        let closeX = w - 14 - closeW
        let restartX = closeX - 10 - restartW
        closeBtn.frame = NSRect(x: closeX, y: btnY, width: closeW, height: 30)
        restartBtn.frame = NSRect(x: restartX, y: btnY, width: restartW, height: 30)

        icon.frame = NSRect(x: 14, y: floor((h - 16) / 2), width: 16, height: 16)
        let lh = ceil(label.intrinsicContentSize.height)
        let lx: CGFloat = 14 + 16 + 10
        label.frame = NSRect(x: lx, y: floor((h - lh) / 2), width: max(0, restartX - 8 - lx), height: lh)
    }
}
