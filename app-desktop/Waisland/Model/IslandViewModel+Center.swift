import Foundation

/// 岛内工具服务、通知跳转、知识库事件流与定时任务都持有岛的视图模型;
/// 这些入口原样转给会话中心,调用方不必区分会话归谁管。
@MainActor
extension IslandViewModel {
    var chatSessions: [ChatSession] {
        get { center.chatSessions }
        set { center.chatSessions = newValue }
    }
    var mainChat: ChatSession { center.mainChat }
    var botCluster: BotCluster { center.botCluster }

    static var sidechatReadDefault: Int { SessionCenter.sidechatReadDefault }

    func cancel(_ chat: ChatSession) { center.cancel(chat) }
    func liveSession(forThread id: String) -> ChatSession? { center.liveSession(forThread: id) }
    func claimComputerLease(_ chat: ChatSession) -> ChatSession? { center.claimComputerLease(chat) }
    func session(forToolKey key: String) -> ChatSession? { center.session(forToolKey: key) }

    @discardableResult
    func runJob(_ job: ScheduledJob, trigger: JobTrigger = .manual) -> Bool {
        center.runJob(job, trigger: trigger)
    }

    func handleWikiEvents(_ events: [WikiEvent], offline: Bool) {
        center.handleWikiEvents(events, offline: offline)
    }

    func sidechatList(includeClosed: Bool, limit: Int) async -> String {
        await center.sidechatList(includeClosed: includeClosed, limit: limit)
    }

    func sidechatTranscript(id: String, start: Int?, limit: Int) async -> (text: String?, error: String?) {
        await center.sidechatTranscript(id: id, start: start, limit: limit)
    }

    func askLocalConfirm(in chat: ChatSession, header: String, question: String,
                         confirm: String, cancel: String, timeout: TimeInterval = 90) async -> Bool {
        await center.askLocalConfirm(in: chat, header: header, question: question,
                                     confirm: confirm, cancel: cancel, timeout: timeout)
    }
}
