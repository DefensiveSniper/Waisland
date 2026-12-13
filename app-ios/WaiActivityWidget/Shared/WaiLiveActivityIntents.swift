import AppIntents
import Foundation

/// LiveActivityIntent 在主 App 进程内执行时的轻量分发总线，供 MobileBridgeModel 注册处理回调。
@MainActor
public enum WaiLiveActivityActionBus {
    public static var onApproval: (@MainActor @Sendable (UUID, Bool) async -> Void)?
    public static var onQuickAnswer: (@MainActor @Sendable (UUID, String, String) async -> Void)?
    public static var onWikiHeld: (@MainActor @Sendable (String, Bool) async -> Void)?
}

/// 锁屏 / 灵动岛一键审批意图：声明 requiresAuthentication，强制解锁后在主 App 内走 E2EE 发送裁决。
public struct WaiApprovalLiveIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "WAI 审批裁决"
    public static let description = IntentDescription("解锁后批准或拒绝 WAI 当前待决操作。")
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "审批标识")
    public var approvalID: String

    @Parameter(title: "是否允许")
    public var approve: Bool

    public init() {
        self.approvalID = ""
        self.approve = false
    }

    public init(approvalID: UUID, approve: Bool) {
        self.approvalID = approvalID.uuidString
        self.approve = approve
    }

    public func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: approvalID) else { return .result() }
        let handler = await MainActor.run { WaiLiveActivityActionBus.onApproval }
        if let handler { await handler(uuid, approve) }
        return .result()
    }
}

/// 锁屏 / 灵动岛二选一问答快捷提交意图：仅用于非敏感二选一问题，凭证类永不下发此动作。
public struct WaiQuickAnswerLiveIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "WAI 快捷回答"
    public static let description = IntentDescription("解锁后直接提交 WAI 二选一问题的答案。")
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "请求标识")
    public var requestID: String

    @Parameter(title: "问题标识")
    public var questionID: String

    @Parameter(title: "答案")
    public var answer: String

    public init() {
        self.requestID = ""
        self.questionID = ""
        self.answer = ""
    }

    public init(requestID: UUID, questionID: String, answer: String) {
        self.requestID = requestID.uuidString
        self.questionID = questionID
        self.answer = answer
    }

    public func perform() async throws -> some IntentResult {
        guard let uuid = UUID(uuidString: requestID), !questionID.isEmpty, !answer.isEmpty else {
            return .result()
        }
        let handler = await MainActor.run { WaiLiveActivityActionBus.onQuickAnswer }
        if let handler { await handler(uuid, questionID, answer) }
        return .result()
    }
}

/// 锁屏 / 灵动岛知识库待收录投稿快捷确认意图。
public struct WaiWikiHeldLiveIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "WAI 知识库收录裁决"
    public static let description = IntentDescription("解锁后确认收录或忽略知识库投稿。")
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "投稿标识")
    public var heldID: String

    @Parameter(title: "是否收录")
    public var approve: Bool

    public init() {
        self.heldID = ""
        self.approve = false
    }

    public init(heldID: String, approve: Bool) {
        self.heldID = heldID
        self.approve = approve
    }

    public func perform() async throws -> some IntentResult {
        guard !heldID.isEmpty else { return .result() }
        let handler = await MainActor.run { WaiLiveActivityActionBus.onWikiHeld }
        if let handler { await handler(heldID, approve) }
        return .result()
    }
}
