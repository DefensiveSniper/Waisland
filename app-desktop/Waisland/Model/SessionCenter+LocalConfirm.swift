import Foundation

/// 岛自己弹的「是 / 否」确认卡,给 waisland MCP 工具在调用中途问用户用(目前是科研通的发布与采纳)。
///
/// 内核只按工具注解决定弹不弹审批卡、不看档位,所以「只在 Ask 档才问」要由岛自己做:
/// 工具注解标成不触发内核审批,工具实现里按调用方会话的档位决定要不要走这里。
/// 卡片挂在调用方会话的问答卡位上(和内核 request_user_input 同一套 UI 与清理路径),
/// 会话被打断、切走上游时问答卡会被统一回空答案,这里即按「取消」处理。
extension SessionCenter {
    /// 弹卡并等用户裁决:点了 `confirm` 返回 true;点了另一项、超时或卡被清理返回 false。
    func askLocalConfirm(in chat: ChatSession, header: String, question: String,
                         confirm: String, cancel: String,
                         timeout: TimeInterval = 90, registerCancel: ((@escaping () -> Void) -> Void)? = nil) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let q = UserInputQuestion(
                id: "choice", header: header, question: question, isSecret: false,
                options: [UserInputOption(label: confirm, description: ""),
                          UserInputOption(label: cancel, description: "")])
            // respond 自带只答一次的闸,所以超时与用户点击谁先到都只 resume 一次。
            var timer: Task<Void, Never>?
            let req = UserInputRequest(questions: [q]) { answers in
                timer?.cancel()
                cont.resume(returning: answers["choice"]?.first == confirm)
            }
            // 目标关闭与超时共用撤卡路径，排队的请求也需要从会话中移除。
            let dismiss = { [weak self, weak chat] in
                req.respond([:])
                if let self, let chat { self.withdrawLocalConfirm(req, from: chat) }
            }
            timer = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(timeout)) }
                catch { return }
                dismiss()
            }
            surfaceLocalConfirm(req, in: chat)
            registerCancel?(dismiss)
        }
    }

    /// 把岛自己的卡挂上调用方会话的问答卡位:响一声、发通知、前台就转过去,后台标未读。凭证卡也走这里。
    func surfaceLocalConfirm(_ req: UserInputRequest, in chat: ChatSession) {
        // 定时任务的会话没人看着:卡挂到用户正看着的会话上
        let host = chat.role == .job ? attentionChat : chat
        MobileBridgeHub.shared.publishUserInput(req, chat: chat)
        guard host.present(req) else { return }   // 已有卡在等:排队,答完上一张自动弹下一张
        playSessionSound(.approval, for: host)
        NotificationManager.shared.notifyUserInput(
            question: req.questions.first?.question ?? "",
            sessionTitle: notifySessionTitle(for: chat), threadID: host.threadID,
            sessionIsBackground: !isOnScreen(host))
        if isForeground(host) { attend(host, .card) } else { host.unread = true }
    }

    /// 超时撤卡:还挂着就收起(有排队的接着弹),在队里就移出;挂到别的会话上的一并撤掉。
    private func withdrawLocalConfirm(_ req: UserInputRequest, from chat: ChatSession) {
        chat.withdrawUserInput(req.id)
        if chat.role == .job { retractForwardedUserInput(req.id) }
        MobileBridgeHub.shared.settleUserInput(req.id)
    }
}
