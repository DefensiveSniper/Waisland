import Foundation

/// 知识库投稿在主会话这边只剩两件事;每份投稿怎么样了,在首页时间线的「知识库投稿」卡里看。
/// - **通知轮**:外部投稿入队、纳入、被拒、待确认时经 `postToMain` 起一轮,模型知情并可对用户说一句。
///   入队后模型还不知道就失败了的,也投一次失败;之后的重试失败不再投。
///   没纳入与失败只给投稿编号不给原因,模型用 wiki_status 自己查清再讲。
/// - **系统通知**:只在等你确认时;要你定的投稿在首页「等你处理」里。
@MainActor
extension SessionCenter {

    /// `WikiEventFeed` 读到一批增量后调。`offline` = 启动时读到的离线期间事件,合成一句摘要。
    func handleWikiEvents(_ events: [WikiEvent], offline: Bool) {
        // 首页时间线列全部来源的投稿,先让它重读;下面只处理要告诉主会话的那部分
        NotificationCenter.default.post(name: WikiEventFeed.didReceive, object: nil)
        // 内部来源只关心「等你确认」;外部投稿各状态都可能要告诉模型。
        let visible = events.filter { $0.source == "inbox" || $0.kind == "held" }
        guard !visible.isEmpty else { return }
        if offline {
            handleOfflineWikiEvents(visible)
            return
        }
        // 一批里同一条投稿只取最新状态(同一批里入队并纳入,只说一次「已纳入」)。
        var latest: [String: WikiEvent] = [:]
        var order: [String] = []
        for e in visible {
            if latest[e.id] == nil { order.append(e.id) }
            latest[e.id] = e
        }
        let batch = order.compactMap { latest[$0] }
        for e in batch where e.kind == "held" { notifyWikiHeld(e) }
        let enqueuedHere = Set(visible.filter { $0.kind == "enqueued" }.map(\.id))
        let notices = Self.wikiNoticeEvents(batch, enqueuedInBatch: enqueuedHere,
                                            pending: Set(pendingWikiNotices.map(\.id)))
        for e in notices {
            queueWikiNotice(id: e.id, line: WikiEventText.noticeLine(e), lookup: WikiEventText.needsLookup(e),
                            contextOnly: e.kind == "enqueued")
        }
        flushMainNotices()
    }

    /// 这一批里哪些外部投稿要进通知轮。入队、纳入、被拒、待确认都投。
    /// 失败只在模型还不知道这条投稿时投一次:入队就在这一批里(合并很快就失败,同批只剩失败这个最新状态),
    /// 或入队那行还在待投表里没投出(新状态原地替换)。之后的重试失败只改卡片。
    nonisolated static func wikiNoticeEvents(_ batch: [WikiEvent], enqueuedInBatch: Set<String>,
                                             pending: Set<String>) -> [WikiEvent] {
        batch.filter { e in
            guard e.isExternal else { return false }
            if ["enqueued", "merged", "rejected", "held"].contains(e.kind) { return true }
            return e.kind == "failed" && (enqueuedInBatch.contains(e.id) || pending.contains(e.id))
        }
    }

    private func handleOfflineWikiEvents(_ events: [WikiEvent]) {
        var latest: [String: WikiEvent] = [:]
        for e in events { latest[e.id] = e }
        let pendingHeld = latest.values.filter { $0.kind == "held" }.sorted { $0.seq < $1.seq }
        if let first = pendingHeld.first { notifyWikiHeld(first, count: pendingHeld.count) }
        let external = latest.values.filter(\.isExternal).sorted { $0.seq < $1.seq }
        guard !external.isEmpty, let digest = WikiEventText.offlineDigest(events) else { return }
        let details = external
            .filter { ["merged", "rejected", "held"].contains($0.kind) }
            .map { WikiEventText.noticeLine($0) }
        queueWikiNotice(id: "offline-\(external.last?.seq ?? 0)",
                        line: ([digest + "。"] + details).joined(separator: "\n"),
                        lookup: external.contains { $0.kind == "rejected" }, contextOnly: false)
        flushMainNotices()
    }

    // MARK: - 通知轮

    private func queueWikiNotice(id: String, line: String, lookup: Bool, contextOnly: Bool) {
        if let i = pendingWikiNotices.firstIndex(where: { $0.id == id }) {
            pendingWikiNotices[i].line = line
            pendingWikiNotices[i].lookup = lookup
            pendingWikiNotices[i].contextOnly = contextOnly
        } else {
            pendingWikiNotices.append((id, line, lookup, contextOnly))
        }
    }

    /// 主会话空闲、主动性不是「关」、不在静默时段时,把待投的知识库通知交出去:
    /// 这一批全是「已收下」就只记进主会话的历史,不起轮;否则整批并进通知轮。
    /// 由 `flushMainNotices` 开头调用;分钟表也会调,静默时段一结束就投出。
    func drainWikiNotices() {
        guard !pendingWikiNotices.isEmpty else { return }
        if Proactivity.current == .off { pendingWikiNotices = []; return }
        let main = mainChat
        guard main.isIdle, !main.isReconfiguring, !JobScheduler.isQuietHours() else { return }
        let text = WikiEventText.noticeText(pendingWikiNotices.map(\.line),
                                            lookup: pendingWikiNotices.contains { $0.lookup })
        let contextOnly = pendingWikiNotices.allSatisfy(\.contextOnly)
        pendingWikiNotices = []
        if contextOnly { pendingMainContext.append(text) } else { pendingMainNotices.append(text) }
    }

    // MARK: - 系统通知

    private func notifyWikiHeld(_ e: WikiEvent, count: Int = 1) {
        guard Proactivity.current != .off, !JobScheduler.isQuietHours() else { return }
        let body = count > 1 ? "有 \(count) 条知识库投稿等你确认" : WikiEventText.row(e)
        // 要你定的投稿在首页「等你处理」里,主会话里已没有卡片:通知不挂主会话,也不标它未读
        NotificationManager.shared.notifyWikiHeld(body: body, sessionIsBackground: !isOnScreen(mainChat))
    }
}
