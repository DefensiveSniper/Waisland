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
    private static var counter = 0

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// `caller` 为 nil(后台自动化轮)时按主会话的档位算、卡也弹在主会话里。
    static func call(_ name: String, _ args: [String: Any], island: IslandViewModel?,
                     caller: ChatSession?) async -> EventKitService.Outcome? {
        guard name.hasPrefix("browser_") else { return nil }
        guard let panel else { return .fail("主窗口还没就绪,稍后再试。") }
        prune(panel)
        do {
            return .done(try await run(name, args, panel: panel, asker: Asker(island: island, chat: caller ?? island?.mainChat)))
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    /// 在调用方会话里弹确认卡。
    @MainActor
    private struct Asker {
        let island: IslandViewModel?
        let chat: ChatSession?

        var asksEveryTime: Bool { chat?.permissionMode == .ask }

        /// 等用户裁决;没同意就抛错,让模型停下来问用户。
        func confirm(_ question: String, action: String) async throws {
            guard let island, let chat else { throw Failure(message: "没法弹确认卡问用户,没有执行。") }
            let allowed = await island.askLocalConfirm(in: chat, header: "内置浏览器",
                                                       question: question + "允许这一次吗？",
                                                       confirm: action, cancel: "拒绝", timeout: 300)
            if !allowed {
                throw Failure(message: "用户在确认卡上拒绝了,或 5 分钟内没有确认,没有执行。别重试,先问用户要怎么做。")
            }
        }
    }

    private static func run(_ name: String, _ args: [String: Any], panel: RightPanelModel,
                            asker: Asker) async throws -> String {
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
            await settle(session, navigation: true)
            return try await report(tab, session, driver(for: id, session: session), action: "已打开")
        case "browser_tabs":
            // 按面板上从左到右的顺序,用户开的标签也编号列进来
            let rows = panel.tabs.compactMap { item -> String? in
                guard case .web(let url) = item.kind else { return nil }
                let session = panel.browserSession(for: item)
                var notes = [item.openedByWAI ? "WAI 开的" : "用户开的"]
                if item.id == panel.selectedID, !panel.isCollapsed { notes.append("用户正在看") }
                if session.isLoading { notes.append("加载中") }
                let address = session.currentURL?.absoluteString ?? url.absoluteString
                return "\(label(for: item.id))  \(address)  「\(item.displayName)」(\(notes.joined(separator: ",")))"
            }
            return rows.isEmpty ? "内置浏览器里还没有网页标签。用 browser_open 开一个。" : rows.joined(separator: "\n")
        default:
            break
        }

        guard let tab = string("tab") else { throw Failure(message: "缺少 tab(标签号,如 t1)") }
        guard let id = tabs[tab], let item = panel.tabs.first(where: { $0.id == id }) else {
            throw Failure(message: "没有标签 \(tab):可能已被关掉。用 browser_tabs 看还有哪些,或 browser_open 新开一个。")
        }
        let session = try start(id, panel: panel)
        let driver = driver(for: id, session: session)

        switch name {
        case "browser_navigate":
            if let raw = string("url") {
                guard let address = BrowserAddress.parse(raw) else { throw Failure(message: "认不出这个网址:\(raw)") }
                session.load(address.url)
            } else {
                switch string("action") {
                case "back": session.goBack()
                case "forward": session.goForward()
                case "reload": session.reloadOrStop()
                default: throw Failure(message: "要给 url,或 action 为 back、forward、reload")
                }
            }
            await settle(session, navigation: true)
            return try await report(tab, session, driver, action: "已打开")
        case "browser_snapshot":
            await settleForRead(session)
            return try await report(tab, session, driver, action: nil, maxChars: args["max_chars"] as? Int)
        case "browser_click":
            guard let ref = string("ref") else { throw Failure(message: "缺少 ref(快照里的编号)") }
            if asker.asksEveryTime {
                let target = try driver.describe(ref)
                try await asker.confirm("WAI 要在 \(site(session)) 上点\(target)。", action: "点击")
            }
            let loadingAt = session.isLoading ? session.displayedURL : nil
            return try await actAndReport(tab: tab, id: id, session: session, driver: driver, panel: panel,
                                          loadingAt: loadingAt) {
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
                try await asker.confirm("WAI 要在 \(field.site) 的「\(field.name)」框里填入\(what)。", action: "填入")
            }
            let done = try await driver.fill(ref, text: text, allowedHosts: hosts)
            if credentialHosts != nil { driver.sensitiveValues.insert(text) }
            await settle(session, navigation: false)
            return try await report(tab, session, driver, action: done)
        case "browser_press":
            guard let key = string("key") else { throw Failure(message: "缺少 key") }
            if asker.asksEveryTime, BrowserDriver.keys[key] != nil {
                try await asker.confirm("WAI 要在 \(site(session)) 的页面上按 \(key) 键。", action: "按下")
            }
            return try await actAndReport(tab: tab, id: id, session: session, driver: driver, panel: panel,
                                          loadingAt: nil) {
                try await driver.press(key)
            }
        case "browser_scroll":
            let dy = (args["dy"] as? Double) ?? (args["dy"] as? Int).map(Double.init) ?? 800
            let done = try await driver.scroll(dy: dy)
            try? await Task.sleep(nanoseconds: 300_000_000)
            return try await report(tab, session, driver, action: done)
        case "browser_text":
            await settleForRead(session)
            let text = try await driver.text(maxChars: args["max_chars"] as? Int ?? 20000)
            return header(tab, session) + "\n" + text
        case "browser_screenshot":
            let png = try await driver.screenshot()
            let dir = AppPaths.browserProfileRoot.deletingLastPathComponent().appendingPathComponent("browser-shots")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            let file = dir.appendingPathComponent("\(tab)-\(stamp).png")
            try png.write(to: file)
            return header(tab, session) + "\n截图:\(file.path)(用 view_image 打开)"
        case "browser_close":
            tabs.removeValue(forKey: tab)
            drivers.removeValue(forKey: id)
            panel.close(item.id)
            return "已关掉 \(tab)"
        default:
            throw Failure(message: "未知工具:\(name)")
        }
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

    /// 读页面时最多等加载这么久。有的页面一直挂着请求、永远加载不完,到点就读已渲染的部分。
    private static let readLoadLimit = 3.0

    /// 读页面前:没在加载就直接读,动作之后的等待由动作工具自己做完了。
    private static func settleForRead(_ session: BrowserSession) async {
        if session.browser?.isCreated != true {
            let start = Date()
            while session.browser?.isCreated != true, Date().timeIntervalSince(start) < 10 { await pause(0.05) }
            await pause(0.35)   // 刚建好的标签还没开始加载,这时的 isLoading 不算数
        }
        guard session.isLoading else { return }
        let start = Date()
        while session.isLoading, Date().timeIntervalSince(start) < readLoadLimit { await pause(0.1) }
        if !session.isLoading { await pause(0.3) }   // 加载完后脚本常常还要再渲染一下
    }

    /// 等页面稳定:打开网址时最多等 20 秒加载完;点击、按键后先等一下看有没有引起加载,有就等它完。
    /// `loadingAt` 是动作之前页面已在加载时的地址:地址没变还是那次旧加载,不等;点击换了页才等,最多 3 秒。
    private static func settle(_ session: BrowserSession, navigation: Bool, loadingAt: URL? = nil) async {
        let start = Date()
        func waited() -> Double { Date().timeIntervalSince(start) }
        while session.browser?.isCreated != true, waited() < 10 { await pause(0.05) }
        if navigation {
            await pause(0.3)
            while session.isLoading, waited() < 20 { await pause(0.1) }
            await pause(0.4)   // 加载完后脚本常常还要再渲染一下
        } else {
            await pause(0.35)
            if let loadingAt, session.displayedURL == loadingAt { return }
            let limit = loadingAt == nil ? 12 : readLoadLimit
            while session.isLoading, waited() < limit { await pause(0.1) }
            if waited() > 0.5 { await pause(0.3) }
        }
    }

    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func site(_ session: BrowserSession) -> String {
        guard let url = session.currentURL ?? session.displayedURL else { return "当前页面" }
        return url.host ?? url.absoluteString
    }

    private static func header(_ tab: String, _ session: BrowserSession) -> String {
        var lines = ["标签:\(tab)", "网址:\(session.currentURL?.absoluteString ?? session.displayedURL?.absoluteString ?? "")"]
        if let title = session.title, !title.isEmpty { lines.append("标题:\(title)") }
        if session.isLoading { lines.append("页面还在加载,下面的内容可能不完整,需要时稍后再读一次") }
        if let notice = session.notice { lines.append("提示:\(notice)") }
        return lines.joined(separator: "\n")
    }

    /// 动作触发新标签或弹窗时转报新标签号与快照,原标签保留。
    private static func actAndReport(tab: String, id: RightPanelTab.ID, session: BrowserSession, driver: BrowserDriver,
                                     panel: RightPanelModel, loadingAt: URL?,
                                     action: () async throws -> String) async throws -> String {
        let before = Set(panel.tabs.map(\.id))
        panel.agentActingTabID = id
        defer { if panel.agentActingTabID == id { panel.agentActingTabID = nil } }
        let done = try await action()
        await settle(session, navigation: false, loadingAt: loadingAt)
        let added = panel.tabs.filter { !before.contains($0.id) && !$0.isFileTab }
        for item in added { _ = label(for: item.id) }
        if let popupItem = added.last(where: { $0.openerID == id }) ?? added.last {
            let popupLabel = label(for: popupItem.id)
            let popupSession = try start(popupItem.id, panel: panel)
            let popupDriver = self.driver(for: popupItem.id, session: popupSession)
            await settle(popupSession, navigation: true)
            if panel.tabs.contains(where: { $0.id == popupItem.id }) {
                return try await report(popupLabel, popupSession, popupDriver,
                                        action: "\(done)，已新开标签 \(popupLabel)（原页面仍在 \(tab)）")
            }
            await settleForRead(session)
            return try await report(tab, session, driver, action: "\(done)（弹出的临时页面已自动关闭）")
        }
        guard panel.tabs.contains(where: { $0.id == id }) else {
            return "\(done)（标签 \(tab) 已由页面自行关闭）"
        }
        return try await report(tab, session, driver, action: done)
    }

    /// 动作结果 + 标签状态 + 新快照:省掉一轮「做完再看一眼」。
    private static func report(_ tab: String, _ session: BrowserSession, _ driver: BrowserDriver, action: String?,
                               maxChars: Int? = nil) async throws -> String {
        let snapshot = try await driver.snapshot(maxChars: maxChars ?? 16000)
        var out = ""
        if let action { out += action + "\n" }
        out += header(tab, session) + "\n\n" + snapshot
        return out
    }
}
