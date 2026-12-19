import Foundation

/// 侧聊的会话记忆与对话间隙的收尾整理。笔记见
/// .agents/notes/implemented/architecture/2026-12-01-sidechat-wrapup-fork.md。
///
/// 收尾整理 = 另起一个内核进程,从侧聊的线程 fork 出一条不落盘的临时线程,同一个模型在里面跑一轮:
/// 把跨聊天适用的写进共享记忆(remember,人物写 person 类)、按 schema 重写会话记忆并写对齐总结。
/// 产物都是文件,侧聊本身不忙、不起轮、界面不出现任何东西,整理期间照常聊、休眠、关闭。
/// 请求前缀与侧聊相同,沿用它的缓存键。
/// 触发:有新的用户轮,且空闲满 5 分钟不在用户眼前,或被关闭。退出 App 时不整理。
@MainActor
final class SidechatWrapup {
    let thread: String
    let title: String
    /// 整理到第几个用户轮。
    let turns: Int
    let agent: AgentBridge
    weak var chat: ChatSession?
    var task: Task<Void, Never>?
    var unload: AppServerBridge.ShutdownToken?
    var cancelled = false
    /// 分身起进程的工夫用户又起了一轮,fork 截在了半轮上:这次作废,不算失败。
    var superseded = false

    /// 排上之后用户又说过话(在跑或已经答完):fork 可能截在半轮上。
    var movedOn: Bool {
        guard let chat else { return false }
        return chat.isBusy || chat.messages.filter { $0.role == .user }.count > turns
    }

    init(thread: String, title: String, turns: Int, agent: AgentBridge, chat: ChatSession) {
        self.thread = thread
        self.title = title
        self.turns = turns
        self.agent = agent
        self.chat = chat
    }
}

@MainActor
extension SessionCenter {

    /// 空闲多久算「刚聊完」。
    static let sidechatWrapupIdle: TimeInterval = 5 * 60
    /// 一次整理最多跑多久,超过就停掉算没跑成。
    static let sidechatWrapupTimeout: TimeInterval = 10 * 60
    /// 没跑成的隔多久再试。
    static let sidechatWrapupRetry: TimeInterval = 30 * 60

    /// 会话里用户说过几轮(岛投递的通知轮不落用户气泡,不算)。
    func userTurnCount(_ chat: ChatSession) -> Int {
        chat.messages.filter { $0.role == .user }.count
    }

    /// 这条侧聊自上次整理以来有没有新的用户轮。未开启记忆或尚无线程的不整理。
    func needsSidechatWrapup(_ chat: ChatSession) -> Bool {
        chat.role == .side && chat.memoryEnabled && chat.threadID != nil
            && userTurnCount(chat) > chat.wrappedUserTurns
    }

    /// 导入或恢复一条侧聊时接上整理水位:有会话记忆就按它记的轮数,没有就当作已整理(不回头整理旧对话)。
    func adoptWrapupMark(_ chat: ChatSession, thread: String) {
        chat.wrappedUserTurns = SidechatMemoryStore.load(thread: thread)?.wrappedTurns ?? userTurnCount(chat)
    }

    /// 有没整理的内容就排上一次后台整理;正在跑一轮的不整理(fork 会截在半轮上),等它歇下来。
    func startSidechatWrapup(_ chat: ChatSession) {
        guard !schedulingPaused, !isShuttingDown, needsSidechatWrapup(chat), chat.canHibernate, !chat.isReconfiguring, let thread = chat.threadID,
              runningWrapup?.thread != thread, !queuedWrapups.contains(where: { $0.thread == thread }),
              let agent = chat.agent.wrapupFork(of: thread, title: chat.displayTitle) else { return }
        queuedWrapups.append(SidechatWrapup(thread: thread, title: chat.displayTitle, turns: userTurnCount(chat),
                                            agent: agent, chat: chat))
        runNextWrapup()
    }

    /// 侧聊被删除:排着的撤掉,在跑的停掉。
    @discardableResult
    func cancelSidechatWrapup(thread: String) -> Task<Void, Never>? {
        queuedWrapups.removeAll { $0.thread == thread }
        guard let running = runningWrapup, running.thread == thread else { return nil }
        running.cancelled = true
        running.agent.interrupt()
        if let bridge = running.agent as? AppServerBridge { running.unload = bridge.beginShutdown() }
        else { running.agent.endProcess() }
        return running.task
    }

    func runNextWrapup() {
        guard !schedulingPaused, !isShuttingDown, runningWrapup == nil, !queuedWrapups.isEmpty else { return }
        let wrapup = queuedWrapups.removeFirst()
        // 排队期间用户又起了一轮:不在半轮上 fork,歇下来再由分钟表排。
        if wrapup.movedOn { return runNextWrapup() }
        runningWrapup = wrapup
        wrapup.task = Task { [weak self] in
            let failure = await Self.perform(wrapup)
            if let token = wrapup.unload {
                _ = await Task.detached { AppServerBridge.awaitShutdown(token, grace: 12) }.value
            }
            self?.finish(wrapup, failure: failure)
        }
    }

    /// 在分身里跑完整理这一轮;返回没跑成的原因,跑成了返回 nil。模型最后说了什么不看。
    private static func perform(_ wrapup: SidechatWrapup) async -> String? {
        guard !wrapup.cancelled else { return "已取消" }
        let agent = wrapup.agent
        var timedOut = false
        let timeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(sidechatWrapupTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            timedOut = true
            agent.interrupt()
            agent.endProcess()
        }
        defer {
            timeout.cancel()
            agent.endProcess()
        }
        var failure: String?
        var done = false
        for await event in agent.reply(inputItems: [.text(sidechatWrapupNotice)]) {
            switch event {
            case .approval(let card): card.respond(approve: false)   // 没有人看着它,一律不批
            case .userInput(let card): card.respond([:])
            case .turnStarted where wrapup.movedOn:
                wrapup.superseded = true
                agent.interrupt()
            case .error(let message): failure = message
            case .done: done = true
            default: break
            }
        }
        if wrapup.cancelled { return "侧聊已删除" }
        if wrapup.superseded { return "用户又起了一轮" }
        if timedOut { return "超时" }
        return failure ?? (done ? nil : "这一轮没有正常结束")
    }

    private func finish(_ wrapup: SidechatWrapup, failure: String?) {
        // 会话可能在整理期间被关掉又从列表里重新打开,按线程找现在这一个。
        let chat = chatSessions.first { $0.threadID == wrapup.thread } ?? wrapup.chat
        wrapup.task = nil
        defer { runningWrapup = nil; runNextWrapup() }
        guard !wrapup.cancelled, !isShuttingDown else { return }
        if let failure {
            NSLog("WAI sidechat wrapup \(wrapup.thread) failed: \(failure)")
            chat?.wrapupRetryAt = wrapup.superseded ? nil : Date().addingTimeInterval(Self.sidechatWrapupRetry)
        } else if !wrapup.movedOn, chat.map({ userTurnCount($0) <= wrapup.turns && !$0.isBusy }) ?? true {
            chat?.wrappedUserTurns = max(chat?.wrappedUserTurns ?? 0, wrapup.turns)
            chat?.wrapupRetryAt = nil
            SidechatMemoryStore.markWrapped(thread: wrapup.thread, title: wrapup.title, turns: wrapup.turns)
        }
    }

    static let sidechatWrapupNotice = """
        <island_notice kind="sidechat_wrapup" body="hidden">
        这条侧聊刚聊完一段，趁对话间隙整理一下。你是这条侧聊的后台分身，这是岛发起的整理，不是用户发言：\
        这里说的话没有人看到，只能用记忆工具（remember、recall、memory_history、session_memory_*），\
        不要接着做对话里没做完的事。按顺序做：
        1. 共享记忆：这段对话里跨聊天都适用、而且还没记过的东西，用 remember 写进共享记忆——用户的偏好与边界\
        （preference / communication）、长期在做的事与常用工具（context / tool）、用户拍板的决定与原因（decision）。\
        只记稳定的，不记一次性的任务细节；已经记过但有变化的，用同一个 key 再写一次。
        2. 人物关系：对话里提到的用户身边的人，用 remember 写成 person 类，key 用称呼，value 写清和用户的关系、身份、\
        和哪些事有关；已有的人有新信息就更新同一个 key。
        3. 会话记忆：先用 session_memory_read 看已有内容，再用 session_memory_organize 在它的基础上整份重写——\
        notes 写工作笔记（做到哪一步、试过什么、关键路径与数据），conclusions 写已得出的结论；\
        synced 列出写进共享记忆的条目（这次和之前的，写成「[类别] key」），local 列出只属于这条侧聊、\
        不该进共享记忆的内容，open 列出还没定的事。
        没有可记的也正常。做完结束这一轮即可。
        </island_notice>
        """
}
