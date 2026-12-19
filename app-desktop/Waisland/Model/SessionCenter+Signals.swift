import Foundation

/// 观察信号的投递端:研判判了 briefed 的信号进待投表,主会话空闲时起一轮只读的信号轮,
/// 由主会话自己决定开口(tell_user)还是不说;结局写回 `signal-outcomes.jsonl` 供下一次研判参照。
@MainActor
extension SessionCenter {

    /// 每天最多投几条、两条之间至少隔多久、开口后等用户接话多久。
    static let signalDailyCap = 3
    static let signalSpacing: TimeInterval = 30 * 60
    static let signalReplyWindow: TimeInterval = 30 * 60

    /// `ObservationSignalFeed` 读到一批 briefed 后调。
    func handleSignals(_ signals: [ObservationSignal]) {
        for signal in signals {
            pendingSignals.removeAll { $0.id == signal.id }
            pendingSignals.append(signal)
        }
        flushMainNotices()
    }

    /// 由 `flushMainNotices` 带着调(轮结束、分钟表):先结掉等接话超时的、过期的,条件齐了投一条。
    func flushSignals() {
        guard !schedulingPaused, !isShuttingDown, !mainContextInFlight else { return }
        let now = Date()
        if let waiting = signalAwaitingReply, now.timeIntervalSince(waiting.at) >= Self.signalReplyWindow {
            ObservationSignals.record(waiting.id, .unanswered)
            signalAwaitingReply = nil
        }
        for signal in pendingSignals where (signal.expiresAt ?? .distantFuture) <= now {
            ObservationSignals.record(signal.id, .expired)
        }
        pendingSignals.removeAll { ($0.expiresAt ?? .distantFuture) <= now }

        guard !pendingSignals.isEmpty else { return }
        guard UserDefaults.standard.bool(forKey: SettingsKeys.skysightSignals), Proactivity.current != .off else {
            pendingSignals = []
            return
        }
        let main = mainChat
        guard main.isIdle, !main.isReconfiguring, !JobScheduler.isQuietHours(),
              let bridge = main.agent as? AppServerBridge else { return }
        let delivered = ObservationSignals.outcomes().filter { $0.kind == ObservationSignals.Outcome.delivered.rawValue }
        let today = delivered.filter { Calendar.current.isDate($0.at, inSameDayAs: now) }
        guard today.count < Self.signalDailyCap,
              now.timeIntervalSince(delivered.last?.at ?? .distantPast) >= Self.signalSpacing else { return }

        let signal = pendingSignals.removeFirst()
        bridge.armSignalTurn(id: signal.id, brief: signal.brief)
        let agentText = """
            <island_notice kind="observed_signal" id="\(signal.id)" body="hidden"/>
            岛根据屏幕观察整理出一条信号，放在本轮的 observed_signal 上下文里。这一轮只能查看，不能写入。
            结合你和用户的对话判断：值得现在说，就用 tell_user 一两句告诉用户发生了什么、你能帮什么；\
            用户已经知道或不值得打扰，直接结束。这一轮你写的正文用户看不到。
            """
        let firstLine = signal.brief.split(whereSeparator: \.isNewline).first.map(String.init) ?? signal.brief
        runAgentTurn(on: main, userBubble: firstLine, agentInput: [.text(agentText)],
                     islandNotice: true) { [weak self] text, error in
            guard error == nil else { return }
            ObservationSignals.record(signal.id, .delivered)
            if text.told.isEmpty {
                ObservationSignals.record(signal.id, .silent)
            } else {
                ObservationSignals.record(signal.id, .spoken)
                self?.signalAwaitingReply = (signal.id, Date())
            }
        }
    }

    /// 用户在主会话里发言:正等着接话的信号记 answered。
    func noteMainUserTurnForSignals() {
        guard let waiting = signalAwaitingReply else { return }
        signalAwaitingReply = nil
        let kind: ObservationSignals.Outcome =
            Date().timeIntervalSince(waiting.at) < Self.signalReplyWindow ? .answered : .unanswered
        ObservationSignals.record(waiting.id, kind)
    }
}
