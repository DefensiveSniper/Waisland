import Foundation
import Combine

/// 流式滚动的独立观察边界。token 只推进 revision；历史列表不观察该对象，因此不会
/// 因每次冲刷重新 diff 全部消息。
@MainActor
final class TranscriptStreamingState: ObservableObject {
    @Published private(set) var replyID: UUID?
    @Published private(set) var revision: UInt64 = 0

    /// 开始新的流式回复，并推进一次 revision 让滚动跟随建立初始锚点。
    func begin(id: UUID) {
        replyID = id
        revision &+= 1
    }

    /// 只有匹配的 turn 可以结束当前回复，旧 turn 的尾部清理不会影响新 turn。
    func finish(id: UUID) {
        guard replyID == id else { return }
        replyID = nil
        revision &+= 1
    }

    /// 当前回复正文或附件发生实际变化时推进滚动 revision。
    func markUpdated(id: UUID) {
        guard replyID == id else { return }
        revision &+= 1
    }

    /// 完整替换或清空会话时同步复位流式身份。
    func reset() {
        replyID = nil
        revision &+= 1
    }
}

/// 会话区当前要渲染的那一段：尾部窗口内的消息，以及窗口之上是否还有更早的记录。
struct TranscriptWindow {
    let messages: ArraySlice<ChatMessage>
    let hasEarlier: Bool
}

/// 会话历史的独立观察边界。数组只在追加、清空或导入时发布；流式 token 直接修改
/// 当前 `ChatMessage` 引用对象，只刷新对应 MessageRow，不再复制整条历史数组。
@MainActor
final class TranscriptStore: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    let streaming = TranscriptStreamingState()

    /// 渲染窗口一页的消息条数（压缩分割线不计）；起点对齐到轮次开头，实际可能多一条。
    static let windowPageSize = 20
    /// 翻阅过更早记录后，回到底部停留多久把窗口复位到一页。
    var windowResetDelay: Duration = .seconds(300)

    /// 窗口起点锚定的消息；nil = 默认窗口（最近一页，随新消息滑动）。
    /// 按身份锚定：翻阅途中有新消息进来，顶部正在看的那条不会被挤出窗口。
    @Published private(set) var windowAnchorID: UUID?
    private var windowResetTask: Task<Void, Never>?
    private var viewportAtBottom = true

    var streamingReplyID: UUID? { streaming.replyID }

    /// 会话区只渲染这一段；完整 `messages` 仍是查找、流式与反馈的唯一数据源。
    var window: TranscriptWindow {
        let start = windowStartIndex
        let hasEarlier = messages[..<start].contains { $0.compactionEvent == nil }
        return TranscriptWindow(messages: messages[start...], hasEarlier: hasEarlier)
    }

    private var windowStartIndex: Int {
        if let anchor = windowAnchorID, let index = messages.firstIndex(where: { $0.id == anchor }) {
            return index
        }
        return latestPageStart
    }

    var latestPageStart: Int {
        Self.windowStart(in: messages, before: messages.count, count: Self.windowPageSize)
    }

    /// 窗口往前再放一页，起点对齐到轮次开头。
    func revealEarlierHistory() {
        let start = windowStartIndex
        guard start > 0 else { return }
        let newStart = Self.windowStart(in: messages, before: start, count: Self.windowPageSize)
        guard newStart < start else { return }
        windowAnchorID = messages[newStart].id
        viewportAtBottom = false
        cancelWindowReset()
    }

    /// 视图告知视口是否贴底：贴底起复位计时，离开底部即取消。
    func noteViewport(atBottom: Bool) {
        viewportAtBottom = atBottom
        if atBottom { scheduleWindowReset() } else { cancelWindowReset() }
    }

    private func scheduleWindowReset() {
        guard windowAnchorID != nil, windowResetTask == nil else { return }
        let delay = windowResetDelay
        windowResetTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.windowResetTask = nil
            if self.viewportAtBottom { self.windowAnchorID = nil }
        }
    }

    private func cancelWindowReset() {
        windowResetTask?.cancel()
        windowResetTask = nil
    }

    private func resetWindow() {
        cancelWindowReset()
        if windowAnchorID != nil { windowAnchorID = nil }
    }

    /// 从 `end` 往前数够 `count` 条（压缩分割线不计），再退到所在轮次的开头，不把一问一答劈开。
    static func windowStart(in messages: [ChatMessage], before end: Int, count: Int) -> Int {
        var index = end
        var counted = 0
        while index > 0, counted < count {
            index -= 1
            if messages[index].compactionEvent == nil { counted += 1 }
        }
        while index > 0, !isTurnStart(messages, at: index) { index -= 1 }
        return index
    }

    /// 轮次开头 = 用户消息，或前面不是用户消息的助手消息（通知等孤立回复）。
    private static func isTurnStart(_ messages: [ChatMessage], at index: Int) -> Bool {
        let message = messages[index]
        guard message.compactionEvent == nil else { return false }
        if message.role == .user { return true }
        var previous = index - 1
        while previous >= 0, messages[previous].compactionEvent != nil { previous -= 1 }
        return previous < 0 || messages[previous].role != .user
    }

    /// 一次性替换完整会话，供历史导入、快照和自检使用。
    func replace(with newMessages: [ChatMessage]) {
        messages = newMessages
        resetWindow()
        streaming.reset()
    }

    /// 在最前面补上更早的消息(先显示了最近一段、完整记录后到时用),不动流式状态。
    /// 原来不满一页时,默认窗口会往上长出几条、屏幕跟着跳:这时把窗口钉在原来的第一条,
    /// 和翻阅过一样,回到底部停够了再复位。
    func prepend(_ older: [ChatMessage]) {
        guard !older.isEmpty else { return }
        var firstShown: UUID?
        if windowAnchorID == nil, messages.indices.contains(windowStartIndex) {
            firstShown = messages[windowStartIndex].id
        }
        messages.insert(contentsOf: older, at: 0)
        if let firstShown, windowAnchorID == nil,
           let index = messages.firstIndex(where: { $0.id == firstShown }), windowStartIndex < index {
            windowAnchorID = firstShown
            if viewportAtBottom { scheduleWindowReset() }
        }
    }

    /// 批量追加同一轮的用户与助手气泡，只发布一次数组变化。
    func append(contentsOf newMessages: [ChatMessage]) {
        guard !newMessages.isEmpty else { return }
        messages.append(contentsOf: newMessages)
    }

    /// 追加单条系统或状态消息。
    func append(_ message: ChatMessage) {
        messages.append(message)
    }

    /// 在指定消息前插入状态记录；目标不存在时追加到末尾，保证事件不会静默丢失。
    func insert(_ message: ChatMessage, before targetID: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == targetID }) else {
            append(message)
            return
        }
        messages.insert(message, at: index)
    }

    /// 撤掉指定消息(通知轮静默收尾用);命中流式气泡则一并结束其流式身份。
    func remove(ids: [UUID]) {
        let targets = Set(ids)
        guard messages.contains(where: { targets.contains($0.id) }) else { return }
        messages.removeAll { targets.contains($0.id) }
        if let anchor = windowAnchorID, targets.contains(anchor) { resetWindow() }
        if let replyID = streaming.replyID, targets.contains(replyID) { streaming.reset() }
    }

    /// 清空当前会话；同时结束任何流式身份。
    func removeAll() {
        let hadState = !messages.isEmpty || streaming.replyID != nil
        guard hadState else { return }
        messages.removeAll(keepingCapacity: false)
        resetWindow()
        streaming.reset()
    }

    /// 标记当前 turn 的真实回复气泡，UI 不再用“数组最后一条 assistant”猜测流式对象。
    func beginStreamingReply(id: UUID) {
        guard let message = message(id: id) else { return }
        message.isStreaming = true
        streaming.begin(id: id)
    }

    /// 只结束匹配 id 的流式标记，避免旧 turn 的清理误伤已经启动的新 turn。
    func finishStreamingReply(id: UUID) {
        guard streaming.replyID == id else { return }
        if let message = message(id: id) {
            message.finishedAt = Date()
            message.isStreaming = false
        }
        streaming.finish(id: id)
    }

    /// 按 id 修改单条引用消息。数组本身不变，因此历史规模不会放大 token 更新成本。
    @discardableResult
    func updateMessage(id: UUID, _ update: (ChatMessage) -> Bool) -> Bool {
        guard let message = message(id: id) else { return false }
        guard update(message) else { return false }
        streaming.markUpdated(id: id)
        return true
    }

    /// 流式回复通常在队尾，先走 O(1) 快路径；插入系统消息后再回退到 id 查找。
    private func message(id: UUID) -> ChatMessage? {
        if let last = messages.last, last.id == id { return last }
        return messages.first { $0.id == id }
    }
}
