import Foundation

extension SessionCenter {
    /// 用户在卡上作了决定:回执记到跑着这一轮的会话上 —— 工单转来的卡记到工单自己那条,
    /// 不记到正看着的会话。挂在这一轮正在写的回复上,按它已写完的段数定位;
    /// 没有在写的回复(后台工作的卡)就接在最后一条助手回复末尾。
    /// 只在用户亲手作答的入口调用:一轮结束时自动拒绝、空答收卡都不是用户的决定。
    func recordReceipt(owner: CardOwner, shownOn chat: ChatSession, _ make: (Int) -> CardReceipt?) {
        var host = chat
        if case .session(let id) = owner,
           let owned = (chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values)).first(where: { $0.id == id }) {
            host = owned
        }
        let transcript = host.transcript
        let streaming = transcript.streamingReplyID.flatMap { id in transcript.messages.first { $0.id == id } }
        let target = streaming ?? transcript.messages.last {
            $0.role == .assistant && $0.compactionEvent == nil
        }
        guard let target, let receipt = make(target.sealedSegments.count) else { return }
        target.receipts.append(receipt)
    }

    /// 首页上就地答的卡:找出它挂在哪条会话上(当前卡或排队中的)。
    func cardHost(approval id: UUID) -> ChatSession? {
        (chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values)).first {
            $0.pendingApproval?.id == id || $0.queuedApprovals.contains { $0.id == id }
        }
    }

    func cardHost(userInput id: UUID) -> ChatSession? {
        (chatSessions + Array(botCluster.chats.values) + Array(jobRuns.values)).first {
            $0.pendingUserInput?.id == id || $0.queuedUserInputs.contains { $0.id == id }
        }
    }
}
