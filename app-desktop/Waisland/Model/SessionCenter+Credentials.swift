import Foundation

/// 凭证卡:credential_request / credential_save 在调用方会话里弹卡并等用户的决定。
extension SessionCenter {
    /// 弹卡并等结果。用户拒绝、卡被收走(停止这一轮、会话关闭)返回 `.decline`;
    /// 过了 `timeout` 还没人理就撤卡,返回 nil。
    func askCredential(in chat: ChatSession, prompt: CredentialPrompt,
                       timeout: TimeInterval = CredentialTools.cardTimeout) async -> CredentialDecision? {
        await withCheckedContinuation { (cont: CheckedContinuation<CredentialDecision?, Never>) in
            // respond 自带只答一次的闸:超时与用户作答谁先到都只 resume 一次。
            let lock = NSLock()
            var timedOut = false
            let req = UserInputRequest(questions: [prompt.placeholderQuestion], credential: prompt) { answers in
                let expired = lock.withLock { timedOut }
                cont.resume(returning: expired ? nil : CredentialDecision(answers: answers))
            }
            surfaceLocalConfirm(req, in: chat)
            Task { @MainActor [weak chat] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                lock.withLock { timedOut = true }
                req.respond([:])
                chat?.withdrawUserInput(req.id)
                MobileBridgeHub.shared.settleUserInput(req.id)
            }
        }
    }
}
