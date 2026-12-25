import AppKit

@MainActor
extension MainWindowController {
    /// 系统服务只接收本次操作提供的本地文件 URL，不能把任意剪贴板文字当作路径。
    @objc(sendFilesToWAI:userData:error:)
    func sendFilesToWAI(_ pasteboard: NSPasteboard, userData: String?,
                        error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        guard let urls, !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && ["", "localhost"].contains($0.host ?? "") }) else {
            error?.pointee = "请在访达中选择本地文件或文件夹。"
            return
        }
        stageFiles(urls)
    }

    func stageFiles(_ urls: [URL]) {
        surface.attach(urls: urls, batch: Attachment.Batch())
        showDraft()
    }

    func captureRegion() {
        let target = surface.selectedChat
        let app = NSWorkspace.shared.frontmostApplication?.localizedName
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            showSettings(.permissions)
            return
        }
        AppshotService.shared.captureRegion { [weak self, weak target] url in
            guard let url else { return }
            guard let self, let target else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            self.stageRegion(url, frontmostApp: app, target: target)
        }
    }

    /// 截图属于开始框选的会话。用户中途切走时只补入原草稿，已关闭的会话不再接收截图。
    func stageRegion(_ url: URL, frontmostApp: String?, target: ChatSession) {
        let batch = Attachment.Batch(frontmostApp: frontmostApp)
        if surface.selectedChat === target {
            surface.attach(urls: [url], freshPaste: true, batch: batch)
            showDraft()
        } else if surface.center.chatSessions.contains(where: { $0 === target }) {
            target.draftAttachments.append(Attachment(url: url, isFreshPaste: true, batch: batch))
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func showDraft() {
        navigation.rightPanel.isMaximized = false
        navigation.page = .session
        show()
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.surface.hostWindow, window.isKeyWindow,
                  let field = window.contentView?.firstEditableComposer() else { return }
            window.makeFirstResponder(field)
        }
    }
}
