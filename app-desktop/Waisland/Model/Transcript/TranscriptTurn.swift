import Foundation

/// 一次可独立查看的对话轮次；直接持有消息引用，使流式回复能在查看窗口中继续更新。
struct TranscriptTurn: Identifiable {
    let id: UUID
    let userMessage: ChatMessage?
    let assistantMessage: ChatMessage?

    /// 按会话顺序建立“消息 ID → 所属轮次”索引；压缩状态行不属于任何用户轮次。
    static func lookup(in messages: some Sequence<ChatMessage>) -> [UUID: TranscriptTurn] {
        var lookup: [UUID: TranscriptTurn] = [:]
        var pendingUser: ChatMessage?

        for message in messages where message.compactionEvent == nil {
            switch message.role {
            case .user:
                if let pendingUser {
                    register(TranscriptTurn(userMessage: pendingUser, assistantMessage: nil), in: &lookup)
                }
                pendingUser = message
            case .assistant:
                register(TranscriptTurn(userMessage: pendingUser, assistantMessage: message), in: &lookup)
                pendingUser = nil
            }
        }

        if let pendingUser {
            register(TranscriptTurn(userMessage: pendingUser, assistantMessage: nil), in: &lookup)
        }
        return lookup
    }

    /// 使用用户消息作为正常轮次身份；孤立助手消息则使用自身身份。
    private init(userMessage: ChatMessage?, assistantMessage: ChatMessage?) {
        self.userMessage = userMessage
        self.assistantMessage = assistantMessage
        id = userMessage?.id ?? assistantMessage?.id ?? UUID()
    }

    /// 把轮次同时登记到用户和助手消息 ID，保证任一气泡的按钮都打开同一份内容。
    private static func register(_ turn: TranscriptTurn, in lookup: inout [UUID: TranscriptTurn]) {
        if let userMessage = turn.userMessage { lookup[userMessage.id] = turn }
        if let assistantMessage = turn.assistantMessage { lookup[assistantMessage.id] = turn }
    }
}
