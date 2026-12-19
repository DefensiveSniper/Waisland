import AppKit
import Foundation

/// 内置浏览器工具 browser_*:定义与审批档在内核(island_specs/browser.json),内核经 island/tool/call 转来。
/// 标签开在主窗口右侧面板里(用户看得到、能接手)。右侧面板的网页标签 WAI 都能看、能操作,不分谁开的;
/// 标签号 t1、t2… 在 WAI 打开或第一次列出时编上,之后不变。
/// 面板收起或标签没选中时浏览器停放在不显示的窗口里,照样能驱动。
/// browser_fill 带 credential_hosts 时 text 是内核换好的凭证真值:写入前核对网站,之后在快照与正文里遮掉。
/// 点击、填写、按键内核不弹审批卡,由这里按调用方会话的档位自己弹确认卡:Ask 档每次都问,
/// 其余档只在填写涉及隐私(密码、凭证、银行卡、证件号、验证码)时问。
@MainActor
enum BrowserTools {
    /// 主窗口右侧面板;AppDelegate 建好主窗口后挂上。
    static weak var panel: RightPanelModel?

    private static var tabs: [String: RightPanelTab.ID] = [:]
    private static var drivers: [RightPanelTab.ID: BrowserDriver] = [:]
    private static var busy = Set<RightPanelTab.ID>()
    private static var counter = 0

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 仅宿主生成执行状态。网页内容只进入正文和变化摘录，内核无需从页面文案推断动作结果。
    struct Reply: Encodable {
        let text: String
        let feedback: Feedback
    }

    struct Feedback: Encodable {
        enum Execution: String, Encodable { case observed, dispatched, dispatchedAndRead, closed }
        var execution: Execution
        var tab: String?
        var snapshot: BrowserSnapshotHistory.State?
        var highlights: [String]?
        var documentReady: Bool?
        var documentChanged: Bool?
        var openedTabs: [String]?
        var sourceClosed: Bool?
        var scroll: BrowserScrollPosition?
    }

    /// 采用发起调用时的权限，切换档位从下一轮生效。
    static func call(_ name: String, _ args: [String: Any], island: IslandViewModel?,
                     caller: ChatSession?, permission: PermissionMode) async -> EventKitService.Outcome? {
        guard name.hasPrefix("browser_") else { return nil }
        guard let caller else { return .fail("浏览器调用缺少会话。") }
        guard let panel else { return .fail("主窗口还没就绪,稍后再试。") }
        prune(panel)
        do {
            let asker = Asker(island: island, chat: caller, asksEveryTime: permission == .ask)
            let reply = try await run(name, args, panel: panel, asker: asker)
            return .done(String(decoding: try JSONEncoder().encode(reply), as: UTF8.self))
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    /// 在调用方会话里弹确认卡。
    @MainActor
    private struct Asker {
        let island: IslandViewModel?
        let chat: ChatSession

        let asksEveryTime: Bool

        /// 等用户裁决;没同意就抛错,让模型停下来问用户。
        func confirm(_ question: String, action: String, page: BrowserPageState) async throws {
            guard let island else { throw Failure(message: "没法弹确认卡问用户,没有执行。") }
            guard !page.closed else { throw Failure(message: "标签已关闭") }
            defer { page.cancelConfirmation = nil }
            let allowed = await island.center.askLocalConfirm(in: chat, header: "内置浏览器",
                question: question + "允许这一次吗？", confirm: action, cancel: "拒绝", timeout: 300,
                registerCancel: { page.cancelConfirmation = $0 })
            guard !page.closed else { throw Failure(message: "标签已关闭") }
            if !allowed {
                throw Failure(message: "用户在确认卡上拒绝了,或 5 分钟内没有确认,没有执行。别重试,先问用户要怎么做。")
            }
        }
    }

    private static func run(_ name: String, _ args: [String: Any], panel: RightPanelModel,
                            asker: Asker) async throws -> Reply {
        let caller = asker.chat.id
        func string(_ key: String) -> String? {
            (args[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        switch name {
        case "browser_open":
            guard let raw = string("url"), let address = BrowserAddress.parse(raw) else {
                throw Failure(message: "认不出这个网址:\(args["url"] as? String ?? "")")
            }
            let id = panel.openAgentTab(address.url)
            let tab = label(for: id)
            let session = try start(id, panel: panel)
            busy.insert(id)
            defer { busy.remove(id) }
            return try await opened(tab, session, driver(for: id, session: session), caller: caller)
        case "browser_tabs":
            // 按面板上从左到右的顺序,用户开的标签也编号列进来
            let rows = panel.tabs.compactMap { item -> String? in
                guard case .web(let url) = item.kind else { return nil }
                let session = panel.browserSession(for: item)
                var notes = [item.openedByWAI ? "WAI 开的" : "用户开的"]
                if item.id == panel.selectedID, !panel.isCollapsed { notes.append("用户正在看") }
                if let opener = item.openerID, panel.tabs.contains(where: { $0.id == opener }) {
                    notes.append("来源 " + label(for: opener))
                }
                if session.cdp.page.takeClosedPopup() { notes.append("临时弹窗已自行关闭") }
                if session.isLoading { notes.append(session.cdp.page.readable ? "主文档已就绪，仍有资源在加载" : "主文档加载中") }
                let address = session.currentURL?.absoluteString ?? url.absoluteString
                return "\(label(for: item.id))  \(address)  「\(item.displayName)」(\(notes.joined(separator: ",")))"
            }
            let text = rows.isEmpty ? "内置浏览器里还没有网页标签。用 browser_open 开一个。" : rows.joined(separator: "\n")
            return Reply(text: text, feedback: Feedback(execution: .observed))
        default:
            break
        }

        guard let tab = string("tab") else { throw Failure(message: "缺少 tab(标签号,如 t1)") }
        guard let id = tabs[tab], let item = panel.tabs.first(where: { $0.id == id }) else {
            throw Failure(message: "没有标签 \(tab):可能已被关掉。用 browser_tabs 看还有哪些,或 browser_open 新开一个。")
        }
        // 关闭可中断审批，截图独立读取当前视口，两者均不改写元素编号。
        switch name {
        case "browser_close":
            tabs.removeValue(forKey: tab)
            drivers.removeValue(forKey: id)
            panel.close(item.id)
            return Reply(text: "已关掉 \(tab)", feedback: Feedback(execution: .closed, tab: tab))
        case "browser_screenshot":
            let session = try start(id, panel: panel)
            try await session.cdp.page.waitForBrowser()
            let driver = driver(for: id, session: session)
            let png = try await driver.screenshot()
            let dir = AppPaths.browserProfileRoot.deletingLastPathComponent().appendingPathComponent("browser-shots")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let file = dir.appendingPathComponent("\(tab)-\(stamp)-\(UUID().uuidString).png")
            try png.write(to: file)
            return Reply(text: header(tab, session) + "\n截图:\(file.path)(用 view_image 打开)",
                         feedback: Feedback(execution: .observed, tab: tab, documentReady: session.cdp.page.readable))
        default: break
        }
        // 审批或生成快照期间禁止同标签交错重编编号；不同标签可并行。
        guard busy.insert(id).inserted else { throw Failure(message: "标签 \(tab) 有操作进行中，请按顺序调用") }
        defer { busy.remove(id) }
        let session = try start(id, panel: panel)
        let driver = driver(for: id, session: session)

        let page = session.cdp.page
        if name == "browser_snapshot" || name == "browser_text" {
            try await session.cdp.prepareRead(isPopup: session.isPopup)
        } else {
            try await page.wait(seconds: 10, for: .subscription)
            if name != "browser_navigate" { try await page.wait(seconds: 3) }
        }
        let document = page.document
        let navigation = page.navigation
        func perform(_ action: () async throws -> String) async throws -> Reply {
            // 确认卡可能跨越页面切换，不能把已批准的输入发给新文档。
            guard page.readable, document == page.document, navigation == page.navigation else {
                throw Failure(message: "页面已变化，先取快照重新确认")
            }
            let before = Set(page.popups)
            let popupCount = page.popupCount
            session.agentInput = true
            let snapshot = wantsSnapshot(name, args)
            let done = try await driver.perform(snapshot: snapshot, action: action)
            var feedback = Feedback(execution: .dispatched, tab: tab, snapshot: snapshot ? .unavailable : .omitted)
            if name == "browser_scroll", snapshot, page.readable, page.document == document,
               let metrics = try? await session.cdp.call("Page.getLayoutMetrics", timeout: 0.1),
               page.readable, page.document == document {
                feedback.scroll = BrowserScrollPosition(metrics)
            }
            try Task.checkCancellation()
            feedback.documentReady = page.readable
            let children = page.popups.filter { !before.contains($0) }
            var receipt = "\(done) · 标签 \(tab)"
            if let scroll = feedback.scroll {
                receipt += " · 主文档 y=\(scroll.y)px，距底部 \(scroll.remaining)px" + (scroll.atBottom ? "（当前到底）" : "")
            }
            if !children.isEmpty {
                let labels = children.map { label(for: $0) }
                feedback.openedTabs = labels
                receipt += "，已新开标签 " + labels.joined(separator: "、")
            }
            if page.popupCount > popupCount, page.takeClosedPopup() { receipt += "（临时弹窗已自行关闭）" }
            if page.closed {
                feedback.sourceClosed = true
                return Reply(text: receipt + "（来源标签已关闭）", feedback: feedback)
            }
            if page.document != document {
                feedback.documentChanged = true
                receipt += "（已换页，使用新快照的编号）"
            }
            guard snapshot else { return Reply(text: receipt, feedback: feedback) }
            // 输入完成后读取失败只能影响附带快照，不能诱导模型重新提交。
            do {
                if let child = children.last {
                    guard busy.insert(child).inserted else {
                        return Reply(text: receipt + "（新标签正忙，请单独读取）", feedback: feedback)
                    }
                    defer { busy.remove(child) }
                    let popup = try start(child, panel: panel)
                    do {
                        try await popup.cdp.prepareRead(isPopup: true)
                        return try await report(label(for: child), popup, self.driver(for: child, session: popup),
                                                caller: caller, action: receipt, feedback: feedback)
                    } catch {
                        guard popup.cdp.page.closed else { throw error }
                        receipt += "（新标签已关闭，以下为来源页）"
                    }
                }
                return try await report(tab, session, driver, caller: caller, action: receipt, feedback: feedback)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return Reply(text: receipt + "（快照未取得，请用 browser_snapshot 核对，勿重复操作）", feedback: feedback)
            }
        }
        switch name {
        case "browser_navigate":
            if let raw = string("url") {
                guard let address = BrowserAddress.parse(raw) else { throw Failure(message: "认不出这个网址:\(raw)") }
                session.load(address.url)
                if let notice = session.notice { throw Failure(message: notice) }
            } else {
                switch string("action") {
                case "back" where session.canGoBack:
                    session.goBack()
                case "forward" where session.canGoForward:
                    session.goForward()
                case "reload":
                    session.reload()
                case "back", "forward": throw Failure(message: "当前标签没有对应的历史记录")
                default: throw Failure(message: "要给 url,或 action 为 back、forward、reload")
                }
            }
            return try await opened(tab, session, driver, caller: caller)
        case "browser_snapshot":
            return try await report(tab, session, driver, caller: caller, maxChars: args["max_chars"] as? Int)
        case "browser_click":
            guard let ref = string("ref") else { throw Failure(message: "缺少 ref(快照里的编号)") }
            if asker.asksEveryTime {
                let target = try driver.describe(ref)
                try await asker.confirm("WAI 要在 \(site(session)) 上点\(target)。", action: "点击", page: page)
            }
            return try await perform {
                try await driver.click(ref)
            }
        case "browser_fill":
            guard let ref = string("ref") else { throw Failure(message: "缺少 ref(快照里输入框的编号)") }
            let text = args["text"] as? String ?? ""
            // 内核换了凭证真值就一定带 credential_hosts:空列表是用户在卡上放行过的、没填网址的凭证
            let credentialHosts = args["credential_hosts"] as? [String]
            let hosts = credentialHosts.flatMap { $0.isEmpty ? nil : $0 }
            let field = try await driver.field(ref, allowedHosts: hosts)
            let privacy = credentialHosts != nil ? "凭证存储里的密码或 Key" : field.privacy(of: text)
            // 没填网址的凭证,用户刚在凭证确认卡上放行过这一次,不问第二遍
            let approvedJustNow = credentialHosts?.isEmpty == true
            if !approvedJustNow, asker.asksEveryTime || privacy != nil {
                // 隐私内容不上卡,只说是哪一类
                let what = privacy ?? "「\(text.count > 60 ? String(text.prefix(60)) + "…" : text)」"
                try await asker.confirm("WAI 要在 \(field.site) 的「\(field.name)」框里填入\(what)。", action: "填入", page: page)
            }
            return try await perform {
                if credentialHosts != nil { driver.sensitiveValues.insert(text) }
                return try await driver.fill(ref, text: text, allowedHosts: hosts)
            }
        case "browser_press":
            guard let key = string("key") else { throw Failure(message: "缺少 key") }
            if asker.asksEveryTime, BrowserDriver.keys[key] != nil {
                try await asker.confirm("WAI 要在 \(site(session)) 的页面上按 \(key) 键。", action: "按下", page: page)
            }
            return try await perform {
                try await driver.press(key)
            }
        case "browser_scroll":
            let dy = (args["dy"] as? Double) ?? (args["dy"] as? Int).map(Double.init) ?? 800
            return try await perform { try await driver.scroll(dy: dy) }
        case "browser_text":
            let text = try await driver.text(maxChars: args["max_chars"] as? Int ?? 20000)
            return Reply(text: header(tab, session) + "\n" + text,
                         feedback: Feedback(execution: .observed, tab: tab, documentReady: page.readable))
        default:
            throw Failure(message: "未知工具:\(name)")
        }
    }

    static func wantsSnapshot(_ name: String, _ args: [String: Any]) -> Bool {
        (args["snapshot"] as? Bool) ?? (name == "browser_scroll")
    }

    // MARK: 辅助

    /// 用户关掉的标签从名单里去掉。
    private static func prune(_ panel: RightPanelModel) {
        let alive = Set(panel.tabs.map(\.id))
        tabs = tabs.filter { alive.contains($0.value) }
        drivers = drivers.filter { alive.contains($0.key) }
    }

    /// 标签号:同一个标签一直用同一个号,没编过就编下一个。网页「回复」的来源行也用它。
    static func label(for id: RightPanelTab.ID) -> String {
        if let tab = tabs.first(where: { $0.value == id })?.key { return tab }
        counter += 1
        let tab = "t\(counter)"
        tabs[tab] = id
        return tab
    }

    private static func start(_ id: RightPanelTab.ID, panel: RightPanelModel) throws -> BrowserSession {
        guard let item = panel.tabs.first(where: { $0.id == id }) else { throw Failure(message: "标签已被关掉") }
        let session = panel.browserSession(for: item)
        session.startIfNeeded()
        session.retryFeedbackIfNeeded()
        session.reply.cancelPicking()   // 选取中的点击不落到网页上,WAI 的点击也一样
        if session.browser == nil {
            throw Failure(message: session.notice ?? BrowserRuntime.startError ?? "浏览器没能启动")
        }
        return session
    }

    private static func driver(for id: RightPanelTab.ID, session: BrowserSession) -> BrowserDriver {
        if let driver = drivers[id] { return driver }
        let driver = BrowserDriver(cdp: session.cdp)
        drivers[id] = driver
        return driver
    }

    private static func opened(_ tab: String, _ session: BrowserSession, _ driver: BrowserDriver, caller: UUID) async throws -> Reply {
        let page = session.cdp.page
        if let notice = session.notice { throw Failure(message: "标签 \(tab)：\(notice)") }
        do {
            try await page.wait(seconds: 20, for: .opening)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure(message: "标签 \(tab)：\(error.localizedDescription)")
        }
        if let notice = session.notice { throw Failure(message: "标签 \(tab)：\(notice)") }
        return try await report(tab, session, driver, caller: caller, action: "已打开")
    }

    private static func site(_ session: BrowserSession) -> String {
        guard let url = session.currentURL ?? session.displayedURL else { return "当前页面" }
        return url.host ?? url.absoluteString
    }

    private static func header(_ tab: String, _ session: BrowserSession) -> String {
        var lines = ["标签:\(tab)", "网址:\(session.currentURL?.absoluteString ?? session.displayedURL?.absoluteString ?? "")"]
        if let title = session.title, !title.isEmpty { lines.append("标题:\(title)") }
        if session.cdp.page.takeClosedPopup() { lines.append("临时弹窗已自行关闭") }
        if !session.cdp.page.popups.isEmpty {
            lines.append("子标签：" + session.cdp.page.popups.map { label(for: $0) }.joined(separator: "、"))
        }
        if session.isPopup && session.cdp.page.isBlank { lines.append("弹窗仍为初始文档，后续可能跳转") }
        if !session.cdp.page.readable { lines.append("主文档尚未就绪，以下是当前画面，可能仍是上一页") }
        else if session.isLoading { lines.append("主文档已就绪，可使用已显示的内容和控件。仍有资源在加载。") }
        if let notice = session.notice { lines.append("提示:\(notice)") }
        return lines.joined(separator: "\n")
    }

    private static func report(_ tab: String, _ session: BrowserSession, _ driver: BrowserDriver, caller: UUID,
                               action: String? = nil, feedback: Feedback? = nil, maxChars: Int? = nil) async throws -> Reply {
        let snapshot = try await driver.snapshotReport(maxChars: maxChars ?? 16000, caller: caller)
        var info = feedback ?? Feedback(execution: .observed)
        if info.execution == .dispatched { info.execution = .dispatchedAndRead }
        if info.tab != tab { info.scroll = nil }
        info.tab = tab
        info.documentReady = session.cdp.page.readable
        info.snapshot = snapshot.state
        if !snapshot.highlights.isEmpty { info.highlights = snapshot.highlights }
        var out = ""
        if let action { out += action + "\n" }
        out += header(tab, session) + "\n快照：" + snapshot.state.label + "\n\n" + snapshot.text
        return Reply(text: out, feedback: info)
    }
}
