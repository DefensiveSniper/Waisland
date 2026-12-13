import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 凭证存储的离屏图,产物名以 `credentials` 开头:设置页(展开一条、一个框聚焦)、
    /// 主窗口的取用卡与保存卡、当场新填、岛上的像素卡,以及三种回执。全部用假数据,不碰钥匙串与本机存储。
    @MainActor
    static func snapshotCredentials(dir: URL) {
        let drafts = [
            CredentialDraft(id: UUID(), name: "OpenRouter", url: "https://openrouter.ai", account: "me@example.com",
                            password: "", baseURL: "https://openrouter.ai/api/v1", key: "sk-or-v1-9f2c7a1b3e", note: ""),
            CredentialDraft(id: UUID(), name: "GitHub", url: "https://github.com/login", account: "octocat",
                            password: "correct-horse", baseURL: "", key: "", note: ""),
            CredentialDraft(id: UUID(), name: "阿里云控制台", url: "https://aliyun.com", account: "dev-01",
                            password: "battery-staple", baseURL: "", key: "LTAI5t-demo", note: "只读子账号"),
        ]
        let metas: [Credential] = drafts.map { d in
            var c = Credential()
            c.id = d.id!
            c.name = d.name
            c.url = d.url
            c.account = d.account
            c.baseURL = d.baseURL
            c.note = d.note
            c.hasPassword = !d.password.isEmpty
            c.hasKey = !d.key.isEmpty
            return c
        }

        if wanted("credentials-settings") {
            CredentialsSettingsPage.previewDrafts = drafts
            CredentialsSettingsPage.previewExpandFirst = true
            CredentialsSettingsPage.previewFocusedField = "Base URL"
            defer {
                CredentialsSettingsPage.previewDrafts = nil
                CredentialsSettingsPage.previewExpandFirst = false
                CredentialsSettingsPage.previewFocusedField = nil
            }
            let fixture = SettingsSnapshotFixture()
            defer { fixture.remove() }
            let card = SettingsView(surface: IslandViewModel(), selection: .constant(.credentials))
                .settingsFixture(fixture)
                .environment(\.colorScheme, .dark)
            captureSettingsCard(card, size: SettingsView.size, name: "credentials-settings", dir: dir)
        }

        let request = CredentialPrompt(kind: .request, purpose: "登录 github.com，推送 mac-helper 的新分支",
                                       site: "github.com", fields: [.account, .password])
        let save = CredentialPrompt(kind: .save, purpose: "把你刚给的 DeepSeek Key 存起来，以后调接口直接用",
                                    draft: CredentialDraft(name: "DeepSeek", baseURL: "https://api.deepseek.com",
                                                           key: "sk-3a9d0c7e81d"))
        // 模型传了空串的几项:卡上留空框让用户自己填
        let fill = CredentialPrompt(kind: .save, purpose: "上一张卡没有密码框，这次加上了，请填你想用的注册密码",
                                    fields: [.url, .account, .password],
                                    draft: CredentialDraft(name: "Aurora Cloud", url: "https://aurora.example.com/register"))
        CredentialCard.previewCandidates = metas
        defer { CredentialCard.previewCandidates = nil }
        captureCredentialPiece(CredentialCard(prompt: request) { _ in }, width: 700, height: 440,
                               name: "credentials-card-request", dir: dir)
        captureCredentialPiece(CredentialCard(prompt: save) { _ in }, width: 700, height: 300,
                               name: "credentials-card-save", dir: dir)
        captureCredentialIsland(prompt: request, name: "credentials-card-island", dir: dir)
        captureCredentialPiece(CredentialCard(prompt: fill) { _ in }, width: 700, height: 300,
                               name: "credentials-card-save-fill", dir: dir)
        captureCredentialIsland(prompt: save, name: "credentials-card-island-save", dir: dir)
        captureCredentialIsland(prompt: fill, name: "credentials-card-island-save-fill", dir: dir)
        // 首页弹窗最窄(380):五项都点名,选中的那条缺密码,勾选行要换行
        let everything = CredentialPrompt(kind: .request, purpose: "调 OpenRouter 的接口跑一遍评测",
                                          site: "openrouter.ai", fields: CredentialField.allCases)
        captureCredentialPiece(CredentialCard(prompt: everything, title: "「整理冒烟脚本」想用一条凭证") { _ in },
                               width: 420, height: 440, name: "credentials-card-narrow", dir: dir)
        CredentialCard.previewCandidates = []
        captureCredentialPiece(CredentialCard(prompt: request) { _ in }, width: 700, height: 360,
                               name: "credentials-card-new", dir: dir)

        let provided = CardReceipt(id: UUID(), body: .credential(.init(
            kind: .request, name: "GitHub", purpose: "登录 github.com，推送 mac-helper 的新分支",
            items: [.init(label: "账号", value: "octocat"), .init(label: "密码", value: CardReceipt.secretMask)],
            accepted: true)), at: Date(), segment: 0)
        let stored = CardReceipt(id: UUID(), body: .credential(.init(
            kind: .save, name: "DeepSeek", purpose: "把你刚给的 DeepSeek Key 存起来，以后调接口直接用",
            items: [.init(label: "Base URL", value: "https://api.deepseek.com"),
                    .init(label: "Key", value: CardReceipt.keyMask("sk-d4e8c1b07f3a6b2ca91f"), monospaced: true)],
            accepted: true)), at: Date(), segment: 0)
        let updated = CardReceipt(id: UUID(), body: .credential(.init(
            kind: .save, name: "Aurora Cloud", purpose: "上一张卡没有密码框，这次加上了，请填你想用的注册密码",
            updated: true,
            items: [.init(label: "网址", value: "https://aurora.example.com/register"),
                    .init(label: "密码", value: CardReceipt.secretMask)],
            accepted: true)), at: Date(), segment: 0)
        let unsaved = CardReceipt(id: UUID(), body: .credential(.init(
            kind: .request, name: "aistar", purpose: "调 aistar 的接口跑一遍评测",
            items: [.init(label: "Base URL", value: "https://api.example.com/v1"),
                    .init(label: "Key", value: CardReceipt.keyMask("sk-7Qx2b9e41d0c5f8km2Lc"), monospaced: true)],
            accepted: true, note: "写进钥匙串失败，没有存进凭证存储。")), at: Date(), segment: 0)
        let declined = CardReceipt(id: UUID(), body: .credential(.init(
            kind: .request, name: nil, purpose: "登录 github.com，推送 mac-helper 的新分支", items: [],
            accepted: false)), at: Date(), segment: 0)
        captureCredentialPiece(VStack(spacing: 12) {
            ForEach([provided, unsaved, stored, updated, declined]) {
                CardReceiptView(receipt: $0, expanded: false, onToggle: {})
            }
        }.frame(width: 560), width: 620, height: 760, name: "credentials-receipts", dir: dir)
    }

    /// 岛上展开态整窗出图:凭证卡挂在问答卡位上,窗口按问答卡的高度公式取高(卡位 240pt)。
    @MainActor
    private static func captureCredentialIsland(prompt: CredentialPrompt, name: String, dir: URL) {
        guard wanted(name) else { return }
        let titleBar = IslandGeometry.titleBarHeight(notchHeight: NSScreen.main?.notchHeight ?? 38)
        let size = CGSize(width: Layout.expandedWidth, height: Layout.composerHeight + Layout.overlayHeight + titleBar)
        let vm = IslandViewModel()
        vm.mode = .expanded
        vm.messages = [ChatMessage(role: .user, text: "帮我把 mac-helper 的新分支推上去")]
        vm.isBusy = true
        vm.pendingUserInput = UserInputRequest(questions: [prompt.placeholderQuestion], credential: prompt) { _ in }
        let panel = IslandPanel(contentRect: NSRect(origin: .zero, size: size))
        let content = IslandContentView(viewModel: vm)
        content.frame = NSRect(origin: .zero, size: size)
        content.updateStableSizes(
            collapsed: CGSize(width: IslandGeometry.leftWing + vm.notchWidth + IslandGeometry.rightWing,
                              height: IslandGeometry.collapsedHeight),
            expanded: size)
        content.showStable(mode: vm.mode)
        panel.contentView = content
        hideFromScreen(panel)
        panel.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        content.layoutSubtreeIfNeeded()
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent("\(name).png"))
    }

    /// 单张卡片出图:主窗口底色,卡片贴顶。
    @MainActor
    private static func captureCredentialPiece<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String,
                                                        dir: URL) {
        guard wanted(name) else { return }
        let page = VStack(spacing: 0) {
            view
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: width, height: height)
        .background(DeskInk.window)
        .environment(\.colorScheme, .dark)
        captureSettingsCard(page, size: CGSize(width: width, height: height), name: name, dir: dir)
    }
}
