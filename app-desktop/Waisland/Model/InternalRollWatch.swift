import Foundation

extension InternalRollContext {
    @MainActor
    final class Pending {
        enum Target {
            case page(BrowserSession, String, String)
            case file(FileTabSession, URL)
            case terminal(Int)
            case handBack
        }

        let id = UUID()
        let chat: UUID
        let thread: String?
        let tab: UUID
        let label: String
        var target: Target
        let next: String
        var result: String?
        var savedVersion: FileStamp?
        var task: Task<Void, Never>?

        init(chat: ChatSession, tab: UUID, label: String, target: Target, next: String) {
            self.chat = chat.id
            thread = chat.threadID
            self.tab = tab
            self.label = label
            self.target = target
            self.next = next
        }

        func pageMatches() async throws -> Bool {
            guard case .page(let session, let origin, let text) = target else { return false }
            let page = session.cdp.page
            guard page.readable, Self.origin(session.currentURL) == origin else { return false }
            let document = page.document
            let driver = BrowserTools.driver(for: tab, session: session)
            let found = try await driver.containsVisibleText(text)
            return found && page.document == document && page.readable && Self.origin(session.currentURL) == origin
        }

        static func origin(_ url: URL?) -> String? {
            guard let url, let scheme = url.scheme, ["http", "https"].contains(scheme),
                  let host = url.host else { return nil }
            return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
        }
    }

    func install(_ wait: Pending) {
        guard waits[wait.tab] == nil else { return }
        detach(tab: wait.tab)
        if case .file(_, let url) = wait.target {
            links.removeAll { $0.chat == wait.chat && $0.object == .file(url.standardizedFileURL) }
        }
        waits[wait.tab] = wait
        onWaiting?(wait.tab, true)
        guard case .page(let session, _, _) = wait.target else { return }
        session.control.onStopWaiting = { [weak self, weak wait] in
            if let wait { self?.stop(tab: wait.tab) }
        }
        session.control.setWaiting(true)
        // 仅在登记的标签上只读检查目标文字，不重排快照编号。
        wait.task = Task { [weak self, weak wait] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let wait, self?.waits[wait.tab] === wait else { return }
                guard (try? await wait.pageMatches()) == true else { continue }
                self?.resolve(wait, result: "网页出现约定文字，请核对同一对象的实际状态")
                return
            }
        }
    }

    func stop(tab: UUID) {
        guard let wait = waits.removeValue(forKey: tab) else { return }
        wait.task?.cancel()
        onWaiting?(tab, false)
        if case .page(let session, _, _) = wait.target {
            session.control.onStopWaiting = nil
            session.control.setWaiting(false)
        }
    }

    func handBack(tab: UUID, to caller: UUID) {
        guard waits[tab] == nil, let chat = center?.chatSessions.first(where: { $0.id == caller }),
              chat.role == .main || chat.role == .side || chat.role == .research else { return }
        let wait = Pending(chat: chat, tab: tab, label: BrowserTools.label(for: tab),
                           target: .handBack, next: "用户已交还网页，请先获取新快照。")
        install(wait)
        resolve(wait, result: "用户已交还网页，核对页面后继续原任务")
    }

    func cancelWaits(for chat: UUID) {
        for wait in waits.values where wait.chat == chat { stop(tab: wait.tab) }
    }

    func fileChanged(from old: URL, to new: URL?) {
        if new == nil {
            checks.invalidate(old)
            links.removeAll {
                if case .file(let url) = $0.object { return FileTabSession.path(url, isInside: old) }
                return false
            }
        }
        for wait in waits.values {
            guard case .file(let session, let url) = wait.target, FileTabSession.path(url, isInside: old) else { continue }
            guard let new else { stop(tab: wait.tab); continue }
            wait.target = .file(session, FileTabSession.moved(url, from: old, to: new))
        }
    }

    func saved(tab: UUID, url: URL) {
        guard let wait = waits[tab], case .file(_, let path) = wait.target, url == path,
              let version = FileStamp.read(url) else { return }
        wait.savedVersion = version
        resolve(wait, result: "用户已保存约定文件")
    }

    func completed(tab: UUID, command: TerminalRecorder.CommandRecord, summary: String) {
        guard let wait = waits[tab], case .terminal(let n) = wait.target, command.n == n,
              command.unfinished != true else { return }
        resolve(wait, result: summary)
    }

    private func resolve(_ wait: Pending, result: String) {
        guard waits[wait.tab] === wait, wait.result == nil else { return }
        wait.result = result
        // 先保留结果，等原会话空闲。交付前再次检查引用，避免取消后迟到的回执拉起新轮次。
        wait.task = Task { [weak self, weak wait] in
            while let self, let wait, !Task.isCancelled, waits[wait.tab] === wait {
                guard let center, !center.isShuttingDown,
                      let chat = center.chatSessions.first(where: { $0.id == wait.chat }),
                      chat.threadID == wait.thread else {
                    stop(tab: wait.tab)
                    return
                }
                if !center.schedulingPaused, chat.isIdle, !chat.isReconfiguring,
                   !(chat.role == .main && center.mainContextInFlight) {
                    deliver(wait, chat: chat, center: center)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func deliver(_ wait: Pending, chat: ChatSession, center: SessionCenter) {
        guard let result = wait.result, waits[wait.tab] === wait else { return }
        var evidence = result
        var details = BrowserTools.masked(wait.next, tab: wait.tab)
        switch wait.target {
        case .page(let session, let origin, let text):
            if Pending.origin(session.currentURL) != origin { evidence = "页面已切换，停止后续写入并告知用户" }
            details += "\n目标文字 \(BrowserTools.masked(text, tab: wait.tab))"
        case .file(let session, let path):
            if session.selection != path || session.isDirty || FileStamp.read(path) != wait.savedVersion {
                evidence = "文件状态再次变化，保留现状并询问用户"
            }
            details += "\n文件 \(path.path)"
        case .terminal, .handBack: break
        }
        // 在起轮前消费等待，后续重复事件不会重复投递。
        wait.task = nil
        stop(tab: wait.tab)
        record("\(wait.label) \(evidence)", tab: wait.tab, for: chat.id, source: .system, action: .result)
        let context = Snapshot(application: "已登记的单次等待 \(wait.id.uuidString) · \(wait.label) · \(evidence)",
                               untrusted: "登记时的后续步骤及对象，仅供与原会话核对\n" + details)
        let text = """
            <island_notice kind="internal_result" body="hidden"/>
            内置面板有一项等待结束。先只读核对对象、结果和版本。仅继续用户在原任务中明确授权且尚未完成的步骤。
            条件不充分或对象冲突时保留现场。用 tell_user 报告实际结果和剩余步骤。
            """
        center.runAgentTurn(on: chat, userBubble: evidence, agentInput: [.text(text)], islandNotice: true,
                            panelResult: context)
    }
}

extension RightPanelModel {
    /// 使用发起回合的权限决定是否确认，避免中途切档改变本次授权。登记等待不授予写权限。
    func watch(args: [String: Any], chat: ChatSession, center: SessionCenter,
               permission: PermissionMode) async -> EventKitService.Outcome {
        guard accepts(chat), let target = args["target"] as? String,
              let item = tabs.first(where: { objectName($0) == target }),
              let next = args["next"] as? String, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              next.count <= 300, roll.waits[item.id] == nil else {
            return .fail("请核对面板对象、后续步骤及是否已经登记等待。")
        }
        let generation = chat.turnGeneration
        let condition: InternalRollContext.Pending.Target
        let description: String
        switch item.kind {
        case .web:
            let session = browserSession(for: item)
            guard session.control.owner == nil || session.control.owner == chat.id,
                  let text = args["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.count <= 160, session.cdp.page.readable,
                  let origin = InternalRollContext.Pending.origin(session.currentURL) else {
                return .fail("需要已就绪的网页和完成时才会出现的文字。")
            }
            description = "\(target) 在 \(origin) 出现「\(text)」"
            condition = .page(session, origin, text)
        case .file:
            let session = fileSession(for: item)
            guard let url = session.selection else { return .fail("请先打开要等待保存的文件。") }
            description = "保存 \(url.path)"
            condition = .file(session, url)
        case .terminal:
            let session = terminalSession(for: item, startImmediately: false)
            guard !session.isExited else { return .fail("终端已结束。") }
            let n = session.recorder.nextNumber
            description = "\(target) 第 \(n) 条命令结束"
            condition = .terminal(n)
        default: return .fail("请选择网页、文件或终端。")
        }
        let wait = InternalRollContext.Pending(chat: chat, tab: item.id, label: target, target: condition, next: next)
        if case .page = condition, (try? await wait.pageMatches()) != false {
            return .fail("当前已出现目标文字或页面无法核验，请先核对现状。")
        }
        guard chat.turnGeneration == generation, !Task.isCancelled, !chat.planMode else { return .fail("等待未登记。") }
        if permission != .bypass {
            let confirmed = await center.askLocalConfirm(in: chat, header: "等待并继续",
                                                         question: "\(description)后唤醒本会话一次。\n后续步骤：\(next)",
                                                         confirm: "同意等待", cancel: "取消", timeout: 300)
            guard confirmed else { return .fail("等待未登记。") }
        }
        guard !Task.isCancelled, chat.turnGeneration == generation, accepts(chat), roll.waits[item.id] == nil,
              tabs.contains(where: { $0.id == item.id }) else { return .fail("等待未登记。") }
        switch condition {
        case .page(let session, let origin, _):
            guard (session.control.owner == nil || session.control.owner == chat.id),
                  InternalRollContext.Pending.origin(session.currentURL) == origin else { return .fail("网页已变化。") }
        case .file(let session, let url):
            guard session.selection == url else { return .fail("文件已变化。") }
        case .terminal(let n):
            guard terminalSession(for: item, startImmediately: false).recorder.nextNumber == n else {
                return .fail("命令已结束，请直接核对结果。")
            }
        case .handBack: return .fail("请在网页上交还操作权。")
        }
        roll.install(wait)
        return .done("已登记 \(wait.id.uuidString)，等待 \(description)。现在结束本轮，结果将回到本会话。")
    }
}
