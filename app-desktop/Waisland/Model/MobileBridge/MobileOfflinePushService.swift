import Foundation
import WaiMobileCore

/// Mac 端离线推送发送器：当移动端被系统挂起或不在线时，经私有 Bark / 飞书 / 通用 Webhook 发脱敏提醒直达锁屏与手表。
@MainActor
final class MobileOfflinePushService {
    static let shared = MobileOfflinePushService()

    enum Provider: Equatable, Sendable {
        case bark(endpoint: URL)
        case feishu(endpoint: URL)
        case webhook(endpoint: URL)

        var label: String {
            switch self {
            case .bark: return "Bark"
            case .feishu: return "飞书 Webhook"
            case .webhook: return "通用 Webhook"
            }
        }
    }

    struct PushPayload: Equatable, Sendable {
        let id: String
        let category: WaiNotificationCategory
        let title: String
        let subtitle: String?
        let body: String
        let deepLinkURL: String
        let urgent: Bool
    }

    enum PushError: LocalizedError {
        case invalidURL
        case badStatus(Int, String)

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "推送地址格式无效（须为 https:// 开头的完整 Bark 或 Webhook 地址）"
            case .badStatus(let code, let detail):
                return detail.isEmpty ? "推送失败（HTTP \(code)）" : "推送失败（HTTP \(code)）：\(detail)"
            }
        }
    }

    private let session: URLSession
    private let defaults: UserDefaults
    private var sentBarkIDs: Set<String> = []
    private var hasSeededWikiHeld = false
    private var knownWikiHeldIDs: Set<String> = []
    private var runningRunKeys: Set<String> = []
    private var lastPushedReplyKeyByTarget: [String: String] = [:]

    init(session: URLSession = .shared, defaults: UserDefaults = .standard) {
        self.session = session
        self.defaults = defaults
    }

    var isEnabled: Bool {
        defaults.bool(forKey: SettingsKeys.mobilePushEnabled)
    }

    var onlyWhenOffline: Bool {
        defaults.object(forKey: SettingsKeys.mobilePushOnlyWhenOffline) == nil
            ? true : defaults.bool(forKey: SettingsKeys.mobilePushOnlyWhenOffline)
    }

    var notifyReplies: Bool {
        defaults.object(forKey: SettingsKeys.mobilePushNotifyReplies) == nil
            ? true : defaults.bool(forKey: SettingsKeys.mobilePushNotifyReplies)
    }

    var configuredURL: String {
        defaults.string(forKey: SettingsKeys.mobilePushURL) ?? ""
    }

    // MARK: - 业务事件入口

    func notifyApproval(_ dto: BridgeApprovalDTO, hasLiveDevice: Bool) {
        guard shouldPush(hasLiveDevice: hasLiveDevice, isReplyEvent: false) else { return }
        let source = Self.truncateSingleLine(dto.sourceName, fallback: "WAI", maxLength: 18)
        let body: String
        if let email = dto.emailPreview {
            let subject = Self.truncateSingleLine(email.subject, fallback: "未命名邮件", maxLength: 52)
            body = "邮件发送审批：\(subject)"
        } else if let subject = dto.subject, let safe = WaiNotificationPlanner.safeSummary(subject, maxLength: 72) {
            body = safe
        } else if let reason = dto.reason, let safe = WaiNotificationPlanner.safeSummary(reason, maxLength: 72) {
            body = safe
        } else {
            body = dto.kind == "command" ? "等待命令执行审批" : "等待操作权限审批"
        }

        let payload = PushPayload(
            id: Self.approvalPushID(dto.id),
            category: .approval,
            title: "\(source) · 等待审批",
            subtitle: nil,
            body: body,
            deepLinkURL: "waisland://inbox",
            urgent: true
        )
        enqueueSend(payload)
    }

    func withdrawApproval(_ id: UUID) {
        enqueueWithdraw(id: Self.approvalPushID(id))
    }

    func notifyUserInput(_ dto: BridgeUserInputDTO, hasLiveDevice: Bool) {
        guard shouldPush(hasLiveDevice: hasLiveDevice, isReplyEvent: false) else { return }
        let source = Self.truncateSingleLine(dto.sourceName, fallback: "WAI", maxLength: 18)
        let payload: PushPayload
        if dto.restrictedOnMobile {
            payload = PushPayload(
                id: Self.questionPushID(dto.id),
                category: .restrictedCredential,
                title: "\(source) · 需回 Mac 输入凭证",
                subtitle: nil,
                body: "涉及敏感凭证，请回到 Mac 端安全填写",
                deepLinkURL: "waisland://inbox",
                urgent: true
            )
        } else {
            let promptRaw = dto.questions.first.map { q in
                q.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? q.header : q.question
            } ?? ""
            let body = WaiNotificationPlanner.safeSummary(promptRaw, maxLength: 76) ?? "WAI 正在等待你的回复"
            payload = PushPayload(
                id: Self.questionPushID(dto.id),
                category: .question,
                title: "\(source) · 等待回复",
                subtitle: nil,
                body: body,
                deepLinkURL: "waisland://inbox",
                urgent: true
            )
        }
        enqueueSend(payload)
    }

    func withdrawUserInput(_ id: UUID) {
        enqueueWithdraw(id: Self.questionPushID(id))
    }

    func reconcileWikiHeld(_ items: [BridgeWikiHeldDTO], hasLiveDevice: Bool) {
        let currentIDs = Set(items.map(\.id))
        if !hasSeededWikiHeld {
            hasSeededWikiHeld = true
            knownWikiHeldIDs = currentIDs
            return
        }

        for gone in knownWikiHeldIDs.subtracting(currentIDs) {
            enqueueWithdraw(id: Self.wikiHeldPushID(gone))
        }

        if shouldPush(hasLiveDevice: hasLiveDevice, isReplyEvent: false) {
            for item in items where !knownWikiHeldIDs.contains(item.id) {
                let agent = item.agent.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = Self.truncateSingleLine(item.title, fallback: "有新的知识库投稿等待确认", maxLength: 72)
                let payload = PushPayload(
                    id: Self.wikiHeldPushID(item.id),
                    category: .wikiHeld,
                    title: "知识库投稿待收录",
                    subtitle: agent.isEmpty ? nil : Self.truncateSingleLine(agent, fallback: "WAI", maxLength: 18),
                    body: body,
                    deepLinkURL: "waisland://inbox",
                    urgent: false
                )
                enqueueSend(payload)
            }
        }
        knownWikiHeldIDs = currentIDs
    }

    func notifyTurnEnded(
        targetId: String,
        sessionTitle: String,
        replyText: String?,
        error: String?,
        hasLiveDevice: Bool
    ) {
        guard shouldPush(hasLiveDevice: hasLiveDevice, isReplyEvent: true) else { return }
        let title = Self.truncateSingleLine(sessionTitle, fallback: "WAI 主会话", maxLength: 20)
        let deepLink = Self.chatDeepLink(targetId: targetId)

        if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let body = WaiNotificationPlanner.safeSummary(error, maxLength: 84) ?? "本轮任务执行遇到异常，点此查看"
            let payload = PushPayload(
                id: "wai-err-\(Int64(Date().timeIntervalSince1970 * 1000))",
                category: .reply,
                title: "\(title) · 执行异常",
                subtitle: nil,
                body: body,
                deepLinkURL: deepLink,
                urgent: true
            )
            enqueueSend(payload)
            return
        }

        guard let replyText else { return }
        let excerpt = WaiNotificationPlanner.stripMarkdownToExcerpt(replyText, maxLength: 96)
        guard !excerpt.isEmpty else { return }
        let dedupKey = "\(excerpt.prefix(48))"
        guard lastPushedReplyKeyByTarget[targetId] != dedupKey else { return }
        lastPushedReplyKeyByTarget[targetId] = dedupKey

        let payload = PushPayload(
            id: "wai-reply-\(Int64(Date().timeIntervalSince1970 * 1000))",
            category: .reply,
            title: title,
            subtitle: nil,
            body: excerpt,
            deepLinkURL: deepLink,
            urgent: false
        )
        enqueueSend(payload)
    }

    func reconcileLiveRuns(_ runs: [BridgeLiveRunDTO], hasLiveDevice: Bool) {
        let finished = runs.filter { runningRunKeys.contains($0.key) && ($0.outcome == "done" || $0.outcome == "failed") }
        runningRunKeys = Set(runs.filter { $0.outcome == "running" }.map(\.key))
        guard shouldPush(hasLiveDevice: hasLiveDevice, isReplyEvent: true) else { return }

        for run in finished {
            let title = Self.truncateSingleLine(run.title, fallback: "定时任务", maxLength: 20)
            let failed = run.outcome == "failed"
            let raw = run.lockLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? run.line : run.lockLine
            let body = WaiNotificationPlanner.safeSummary(raw, maxLength: 80) ?? (failed ? "定时任务执行失败" : "定时任务已完成")
            let payload = PushPayload(
                id: "wai-run-\(run.key)-\(run.startedAtMs)",
                category: .reply,
                title: failed ? "\(title) · 任务失败" : "\(title) · 已完成",
                subtitle: nil,
                body: body,
                deepLinkURL: Self.chatDeepLink(targetId: run.targetId),
                urgent: failed
            )
            enqueueSend(payload)
        }
    }

    /// 设置页一键验证：向当前输入的推送地址发送测试提醒，返回可读结果。
    func sendTestPush(rawURL: String) async -> Result<String, Error> {
        guard let provider = Self.parseProvider(from: rawURL) else {
            return .failure(PushError.invalidURL)
        }
        let payload = PushPayload(
            id: "wai-test-\(UUID().uuidString.prefix(8))",
            category: .reply,
            title: "WAI 离线推送已连通",
            subtitle: nil,
            body: "锁屏时本消息会经 \(provider.label) 秒达 iPhone 并自动震动镜像到 Apple Watch。",
            deepLinkURL: "waisland://inbox",
            urgent: true
        )
        guard let request = Self.buildRequest(for: payload, provider: provider) else {
            return .failure(PushError.invalidURL)
        }
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let message = Self.extractResponseMessage(data: data)
            guard (200..<300).contains(code) else {
                return .failure(PushError.badStatus(code, message))
            }
            return .success("已通过 \(provider.label) 发送测试提醒")
        } catch {
            return .failure(error)
        }
    }

    // MARK: - 纯函数解析与请求构造（供单测与生产共用）

    static func approvalPushID(_ id: UUID) -> String { "wai-approval-\(id.uuidString)" }
    static func questionPushID(_ id: UUID) -> String { "wai-question-\(id.uuidString)" }
    static func wikiHeldPushID(_ id: String) -> String { "wai-wiki-\(id)" }

    static func chatDeepLink(targetId: String) -> String {
        var comps = URLComponents()
        comps.scheme = "waisland"
        comps.host = "chat"
        comps.queryItems = [URLQueryItem(name: "targetId", value: targetId)]
        return comps.url?.absoluteString ?? "waisland://inbox"
    }

    /// 按中转域名自动推导私有 Bark 服务根地址，避免在源码中硬编码个人域名。
    static func suggestedBarkServerURL(fromRelayURL relay: String) -> String? {
        let trimmed = relay.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
            return nil
        }
        var out = URLComponents()
        out.scheme = (comps.scheme == "ws" || comps.scheme == "http") ? "http" : "https"
        out.host = host
        out.port = comps.port
        out.path = "/bark"
        return out.url?.absoluteString
    }

    /// 识别 Bark（支持官方与自建 /bark/<key>，自动裁掉示例尾部）、飞书 Webhook 与通用 Webhook。
    static func parseProvider(from raw: String) -> Provider? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = comps.host?.lowercased(), !host.isEmpty
        else { return nil }

        guard let rawURL = comps.url else { return nil }
        if host.contains("feishu.cn") || host.contains("larksuite.com") {
            return .feishu(endpoint: rawURL)
        }

        let segments = comps.path.split(separator: "/").map(String.init)
        if host == "api.day.app", let key = segments.first, !key.isEmpty {
            var clean = comps
            clean.path = "/\(key)"
            clean.query = nil
            clean.fragment = nil
            return clean.url.map { .bark(endpoint: $0) }
        }

        if let barkIdx = segments.firstIndex(where: { $0.lowercased() == "bark" }),
           barkIdx + 1 < segments.count {
            let prefix = segments[...barkIdx].joined(separator: "/")
            let key = segments[barkIdx + 1]
            if !key.isEmpty, key.lowercased() != "push" {
                var clean = comps
                clean.path = "/\(prefix)/\(key)"
                clean.query = nil
                clean.fragment = nil
                return clean.url.map { .bark(endpoint: $0) }
            }
        }

        // 单段根路径（不含 hook/webhook/bot 等关键字）视为私有根路径 Bark 服务。
        if segments.count == 1,
           let seg = segments.first,
           !seg.isEmpty,
           !["hook", "webhook", "bot", "notify", "push"].contains(seg.lowercased()) {
            return .bark(endpoint: rawURL)
        }

        return .webhook(endpoint: rawURL)
    }

    static func buildRequest(for payload: PushPayload, provider: Provider) -> URLRequest? {
        let bodyObject: [String: Any]
        let endpoint: URL

        switch provider {
        case .bark(let url):
            endpoint = url
            var dict: [String: Any] = [
                "id": payload.id,
                "title": payload.title,
                "body": payload.body,
                "group": "WAI",
                "level": payload.urgent ? "timeSensitive" : "active",
                "url": payload.deepLinkURL,
                "isArchive": "1",
            ]
            if let subtitle = payload.subtitle, !subtitle.isEmpty {
                dict["subtitle"] = subtitle
            }
            bodyObject = dict

        case .feishu(let url):
            endpoint = url
            let header = payload.subtitle.map { "\(payload.title) · \($0)" } ?? payload.title
            bodyObject = [
                "msg_type": "text",
                "content": ["text": "[WAI] \(header)\n\(payload.body)"],
            ]

        case .webhook(let url):
            endpoint = url
            var dict: [String: Any] = [
                "source": "wai",
                "id": payload.id,
                "category": payload.category.rawValue,
                "title": payload.title,
                "body": payload.body,
                "urgent": payload.urgent,
                "url": payload.deepLinkURL,
            ]
            if let subtitle = payload.subtitle, !subtitle.isEmpty {
                dict["subtitle"] = subtitle
            }
            bodyObject = dict
        }

        guard let data = try? JSONSerialization.data(withJSONObject: bodyObject) else { return nil }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return request
    }

    static func buildWithdrawRequest(id: String, provider: Provider) -> URLRequest? {
        guard case .bark(let endpoint) = provider else { return nil }
        let bodyObject: [String: Any] = [
            "id": id,
            "delete": "1",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: bodyObject) else { return nil }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        return request
    }

    // MARK: - 内部发送调度

    private func shouldPush(hasLiveDevice: Bool, isReplyEvent: Bool) -> Bool {
        guard isEnabled else { return false }
        if isReplyEvent && !notifyReplies { return false }
        if onlyWhenOffline && hasLiveDevice { return false }
        return Self.parseProvider(from: configuredURL) != nil
    }

    private func enqueueSend(_ payload: PushPayload) {
        guard let provider = Self.parseProvider(from: configuredURL),
              let request = Self.buildRequest(for: payload, provider: provider)
        else { return }
        if case .bark = provider {
            sentBarkIDs.insert(payload.id)
            if sentBarkIDs.count > 200 {
                sentBarkIDs.removeFirst()
            }
        }
        let session = self.session
        Task {
            _ = try? await session.data(for: request)
        }
    }

    private func enqueueWithdraw(id: String) {
        guard sentBarkIDs.remove(id) != nil,
              let provider = Self.parseProvider(from: configuredURL),
              let request = Self.buildWithdrawRequest(id: id, provider: provider)
        else { return }
        let session = self.session
        Task {
            _ = try? await session.data(for: request)
        }
    }

    private static func extractResponseMessage(data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = (json["message"] as? String) ?? (json["msg"] as? String) {
            return msg
        }
        return String(data: data.prefix(160), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func truncateSingleLine(_ raw: String, fallback: String, maxLength: Int) -> String {
        let single = raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !single.isEmpty else { return fallback }
        guard single.count > maxLength else { return single }
        return String(single.prefix(max(1, maxLength - 1))) + "…"
    }
}
