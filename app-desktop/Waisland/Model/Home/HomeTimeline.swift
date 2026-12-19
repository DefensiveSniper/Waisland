import Foundation

/// 首页要从盘上与知识库子进程读的「今天发生过的事」:最新一篇每日回顾、有了结果的投稿、今天新记住的事实数。
struct HomeDigest: Equatable, Sendable {
    struct Review: Equatable, Sendable {
        /// 回顾的是哪一天(`yyyy-MM-dd`)
        var day: String
        var url: URL
        var writtenAt: Date
        /// 卡片上要的叙事、时间分配与「看了什么」;文件读不出来时为 nil,退回一行字
        var summary: DailyReviewSummary?
    }

    struct WikiNote: Equatable, Sendable {
        var seq: Int
        var text: String
        var at: Date
        var declined: Bool
        /// 点开详情要用的原事件
        var event: WikiEvent?
        /// 还在处理(排队、失败待重试、批准待合并):时间线上画蓝色呼吸点,不写进往日存档
        var processing = false
    }

    var review: Review?
    var wiki: [WikiNote] = []
    var learnedToday = 0
    /// 近几天「关于你」的变化,按天(`yyyy-MM-dd`):自进化那条卡片列出当天记住、改动、忘掉的事
    var profileChanges: [String: [ProfileChanges.Line]] = [:]
    /// 近几天的回顾内容,按回顾的是哪天:往日存档里的回顾条目据此补成卡片
    var reviews: [String: DailyReviewSummary] = [:]

    /// 画像与回顾在后台线程读,投稿经知识库子命令读;全程只读。
    static func load(now: Date = Date(), calendar: Calendar = .current) async -> HomeDigest {
        async let local = Task.detached(priority: .utility)
            { () -> (Review?, Int, [String: [ProfileChanges.Line]], [String: DailyReviewSummary]) in
            let today = dayString(now, calendar: calendar)
            let learned = EvolveStore.loadProfile()
                .filter { $0.source == "distill" && $0.firstSeen.hasPrefix(today) }.count
            let since = calendar.date(byAdding: .day, value: -HomeTimelineArchive.keepDays,
                                      to: calendar.startOfDay(for: now)).map { dayString($0, calendar: calendar) } ?? today
            let entries = DailyEntry.scan(limit: HomeTimelineArchive.keepDays + 1)
            let latest = latestReview(entries)
            // 往日的回顾也读一遍(每篇几 KB):存档里的旧条目没带卡片内容,按天补上
            var reviews: [String: DailyReviewSummary] = [:]
            for entry in entries {
                if entry.id == latest?.day, let summary = latest?.summary { reviews[entry.id] = summary; continue }
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: entry.path)) else { continue }
                reviews[entry.id] = DailyReviewSummary.parse(String(decoding: data, as: UTF8.self), day: entry.id)
            }
            return (latest, learned, ProfileChanges.linesByDay(since: since), reviews)
        }.value
        let events = await WikiEventFeed.recent(200)
        let (review, learned, changes, reviews) = await local
        return HomeDigest(review: review, wiki: wikiNotes(events), learnedToday: learned, profileChanges: changes,
                          reviews: reviews)
    }

    static func latestReview(_ entries: [DailyEntry]) -> Review? {
        guard let entry = entries.first,
              let written = (try? FileManager.default.attributesOfItem(atPath: entry.path))?[.modificationDate] as? Date
        else { return nil }
        let text = (try? Data(contentsOf: URL(fileURLWithPath: entry.path))).map { String(decoding: $0, as: UTF8.self) }
        return Review(day: entry.id, url: URL(fileURLWithPath: entry.path), writtenAt: written,
                      summary: text.map { DailyReviewSummary.parse($0, day: entry.id) })
    }

    /// `events` 新的在前;每个投稿只留最新状态。有了结果的都要;还在处理的只要收件箱来的外部投稿
    /// (内部整理任务的中间态不上时间线);还在等你的那些在「等你处理」里。
    static func wikiNotes(_ events: [WikiEvent]) -> [WikiNote] {
        let parser = ISO8601DateFormatter()
        var seen = Set<String>()
        return events.compactMap { event in
            if !event.id.isEmpty, !seen.insert(event.id).inserted { return nil }
            let processing = event.isProcessing && event.source == "inbox"
            guard event.isTerminal || processing, let at = parser.date(from: event.ts) else { return nil }
            return WikiNote(seq: event.seq, text: WikiEventText.row(event, showsRejectReason: false), at: at,
                            declined: event.isDeclined, event: event, processing: processing)
        }
    }

    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// 时间线上的一行:今天已经发生的事,或今天接下来的安排。
struct TimelineEntry: Identifiable, Equatable, Codable {
    enum Tone: Equatable, Codable {
        case ok, failed, muted, upcoming, next, running
    }

    enum Target: Equatable, Codable {
        case done(DoneItem)
        case file(URL)
        /// 右侧面板里的详情页
        case detail(PanelDetail)
    }

    let id: String
    /// nil = 没有具体时刻(全天或只有日期)
    var time: Date?
    /// 没有时刻时写在时间栏的字
    var slot: String?
    /// 正在进行的日程的结束时刻
    var until: Date?
    var title: String
    var detail: String?
    var tone: Tone = .ok
    var target: Target?
    /// 每日回顾:时间线里画成卡片(叙事、时间分配),不再是一行字
    var review: DailyReviewSummary? = nil
    /// 自进化跑完当天「关于你」的变化:时间线里画成卡片
    var changes: [ProfileChanges.Line]? = nil
    /// 定时任务没跑成:时间线里画成报错卡,能点重试
    var failure: Failure? = nil
    /// 一次运行(定时任务、记忆固结)的 key:卡片与右侧详情据此从 `RunTracker` 取实时数据。
    /// 存档只保存运行标识，步骤与用时由卡片读取。
    var runKey: String? = nil
    /// 正在跑或排着:时间线画成运行卡片
    var live: Live? = nil
    /// 知识库投稿卡:合进这张卡的各份投稿,新的在上(见 `HomeTimeline.groupWiki`)
    var batch: [TimelineEntry]? = nil

    enum Live: String, Codable {
        case queued, running
    }

    /// 点过重试后原位留下的那行灰色记录
    var isRetryRecord: Bool { id.hasPrefix("retried:") }

    struct Failure: Equatable, Codable {
        let jobID: String
        /// 报错原文
        let raw: String

        /// 报错换成的一句人话;认不出来为 nil,卡上只写「没跑成」
        var reason: String? { Self.reason(raw) }
        /// 卡上那行原文:报错是一段 JSON 时只显示里面的 message,全文悬停可见
        var shown: String { Self.innerMessage(raw) ?? raw }

        static func reason(_ raw: String) -> String? {
            let message = innerMessage(raw)
            if let model = unknownModel(message ?? raw) {
                return "网关上没有这个模型（\(model)），去设置里换一个"
            }
            let text = ((message.map { $0 + " " } ?? "") + raw).lowercased()
            let code = statusCode(raw.lowercased())
            func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
            func with(_ sentence: String, _ fallback: Int? = nil) -> String {
                guard let shown = code ?? fallback else { return sentence }
                return sentence + "（\(shown)）"
            }
            if has("auth_unavailable", "no auth available") {
                return with("模型服务暂时不可用", 503) + "，网关上没有能用的账号"
            }
            if code == 401 || code == 403 || has("invalid api key", "invalid_api_key", "unauthorized", "incorrect api key") {
                return with("模型服务不认这个 Key") + "，去设置里检查一下"
            }
            if has("insufficient_quota", "quota exceeded", "exceeded your current quota") {
                return with("模型服务的额度用完了")
            }
            if code == 429 || has("rate limit", "rate_limit", "too many requests") {
                return with("请求太频繁，被模型服务限流了", 429)
            }
            if has("context length", "context_length", "maximum context", "context window") {
                return "这次的输入超出了模型的上下文长度"
            }
            if code == 504 || has("timed out", "timeout") {
                return with("模型服务太久没有回应")
            }
            if code == 502 || code == 503 || has("service unavailable", "overloaded") {
                return with("模型服务暂时不可用")
            }
            if has("connection refused", "could not connect", "error sending request", "connection reset",
                   "dns error", "network is unreachable") {
                return "连不上模型服务，检查一下网络或代理"
            }
            guard let code else { return nil }
            return code >= 500 ? with("模型服务出错了") : with("模型服务拒绝了这次请求")
        }

        /// 网关常把上游错误原样包成 `{"error":{"message":"…"}}`:取出最里层的 message。
        /// 原文可能被截断成半截 JSON,所以按字段匹配,不整段解析。
        static func innerMessage(_ raw: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: #""message"\s*:\s*"((?:[^"\\]|\\.)*)""#) else {
                return nil
            }
            let range = NSRange(raw.startIndex..., in: raw)
            guard let match = regex.matches(in: raw, range: range).last,
                  let body = Range(match.range(at: 1), in: raw) else { return nil }
            let message = raw[body].replacingOccurrences(of: "\\\"", with: "\"")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? nil : message
        }

        /// 「网关不认这个模型」类报错里的模型名
        static func unknownModel(_ text: String) -> String? {
            let patterns = [
                #"unknown provider for model\s+['"`]?([\w.\-/:]+)"#,
                #"(?:unknown|unsupported|invalid) model[\s:]+['"`]?([\w.\-/:]+)"#,
                #"model[\s:]+['"`]?([\w.\-/:]+)['"`]? (?:does not exist|not found|is not supported)"#,
                #"model_not_found[^\w]+(?:model[\s:]+)?['"`]?([\w.\-/:]+)"#,
            ]
            let range = NSRange(text.startIndex..., in: text)
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      let match = regex.firstMatch(in: text, range: range),
                      let name = Range(match.range(at: 1), in: text) else { continue }
                return String(text[name])
            }
            return nil
        }

        /// 报错里的 HTTP 状态码:认「status 503」「http 503」这类写法
        static func statusCode(_ text: String) -> Int? {
            guard let regex = try? NSRegularExpression(pattern: "(?:status|http)[^0-9a-z]{0,3}([45][0-9]{2})\\b") else {
                return nil
            }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range),
                  let digits = Range(match.range(at: 1), in: text) else { return nil }
            return Int(text[digits])
        }
    }
}

/// 首页的时间线:前几天发生过的、今天到现在已经发生的、正在进行的日程、接下来的安排;
/// 在跑的智能体由画布那张图另给。
struct HomeTimeline: Equatable {
    /// 今天之前的一天:那天发生过的事,时间升序
    struct PastDay: Equatable, Identifiable {
        /// `yyyy-MM-dd`
        let day: String
        let date: Date
        var entries: [TimelineEntry]
        var id: String { day }
    }

    /// 前几天(保留期内),早的在前
    var past: [PastDay] = []
    /// 今天到现在,时间升序
    var earlier: [TimelineEntry] = []
    var ongoing: [TimelineEntry] = []
    /// 全天在前,其次按时刻,只有日期的殿后
    var upcoming: [TimelineEntry] = []
    /// `earlier` 里上次离开首页之后才发生的第一条;nil = 今天没有新的,或分界落在前几天里
    var freshFrom: Int?
    /// 上次离开首页是在今天之前、且那之后前几天里还有事:分界落在 `past` 里的这一天这一条之前
    var pastFreshDay: String?
    var pastFreshID: String?

    /// `archive`:往日存档里保留期内的各天(见 `HomeTimelineArchive`),与数据源里还在的往日条目按 id 合并。
    /// `retries`:首页上点过重试的没跑成(见 `JobRetryLog`),原位各留一行灰色记录。
    /// `runs`:留过底的定时任务运行与结局(见 `RunTracker`),有底的点开看运行详情。
    static func build(today: [TodayItem], done: [DoneItem], digest: HomeDigest, lastVisit: Date?,
                      now: Date, archive: [String: [TimelineEntry]] = [:], retries: [JobRetry] = [],
                      runs: [String: LiveRun.Outcome] = [:],
                      keepDays: Int = HomeTimelineArchive.keepDays,
                      calendar: Calendar = .current) -> HomeTimeline {
        var line = HomeTimeline()
        let keepFrom = calendar.date(byAdding: .day, value: -keepDays, to: calendar.startOfDay(for: now))
            ?? calendar.startOfDay(for: now)
        var records: [String: JobRetry] = [:]
        for retry in retries where retry.failedAt <= now.addingTimeInterval(1) && retry.failedAt >= keepFrom {
            records[retry.entryID] = retry
        }
        // 点过重试、还排着等主会话的那次运行:不另画一行,写进它的灰色记录里
        var queuedRecords: Set<String> = []
        for item in today {
            if item.kind == .job, item.mark == .done, let time = item.time {
                let recordID = JobRetry.entryID(jobID: jobID(item), failedAt: time)
                if records[recordID] != nil {
                    if item.queued { queuedRecords.insert(recordID) }
                    continue
                }
            }
            var entry = TimelineEntry(id: "today:\(item.id)", time: item.time, title: item.title,
                                      detail: item.kind == .evolve ? "大约在这个时候" : item.note,
                                      target: todayTarget(item, now: now, calendar: calendar))
            var runKey: String?
            if item.kind == .job, item.id.hasPrefix("job-run:"), let time = item.time {
                let key = LiveRun.jobKey(jobID: jobID(item), startedAt: time, runID: item.runID)
                runKey = key
                entry.runKey = key
                if item.running || runs[key] != nil { entry.target = .detail(.run(key: key, title: item.title)) }
            }
            if item.kind == .job, let raw = item.failure {
                entry.tone = .failed
                entry.detail = raw
                entry.failure = TimelineEntry.Failure(jobID: jobID(item), raw: raw)
            } else if item.running {
                entry.tone = .running
                entry.live = .running
            } else if item.queued {
                entry.tone = .muted
                entry.live = .queued
            } else if let runKey, runs[runKey] == .stopped {
                entry.tone = .muted
                entry.detail = "停下了"
            }
            switch item.mark {
            case .done:
                line.earlier.append(entry)
            case .past:
                if item.kind == .event, let end = item.end, end > now {
                    entry.until = end
                    entry.detail = nil
                    line.ongoing.append(entry)
                } else {
                    entry.tone = .muted
                    line.earlier.append(entry)
                }
            case .next, .upcoming:
                entry.tone = item.mark == .next ? .next : .upcoming
                if item.time == nil || item.allDay {
                    entry.time = nil
                    entry.slot = item.allDay ? "全天" : "今天"
                }
                line.upcoming.append(entry)
            }
        }
        for (id, retry) in records {
            line.earlier.append(TimelineEntry(id: id, time: retry.failedAt, title: retry.title,
                                              detail: queuedRecords.contains(id) ? "没跑成，等主会话空下来就重跑" : "没跑成，已重试",
                                              tone: .muted, target: .detail(.job(id: retry.jobID, title: retry.title))))
        }
        for item in done {
            let tone: TimelineEntry.Tone = item.outcome == .ok ? .ok : (item.outcome == .failed ? .failed : .muted)
            var entry = TimelineEntry(id: "done:\(item.id)", time: item.time, title: item.title,
                                      detail: item.detail, tone: tone,
                                      target: item.target == .evolve
                                        ? .detail(.profileChanges(day: HomeDigest.dayString(item.time, calendar: calendar)))
                                        : .done(item))
            // 自进化跑完、当天「关于你」有变化:画成卡片,逐条列出记住、改动、忘掉的事
            if item.target == .evolve, item.outcome == .ok,
               let changes = digest.profileChanges[HomeDigest.dayString(item.time, calendar: calendar)],
               !changes.isEmpty {
                entry.title = evolveCardTitle
                entry.detail = nil
                entry.changes = changes
            }
            line.earlier.append(entry)
        }
        let startOfToday = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .day, value: -keepDays, to: startOfToday) ?? startOfToday
        if let review = digest.review, review.writtenAt <= now, review.writtenAt >= oldest {
            line.earlier.append(TimelineEntry(id: "review:\(review.day)", time: review.writtenAt,
                                              title: reviewTitle(review.day, now: now, calendar: calendar),
                                              tone: review.summary.map { $0.narrative == nil ? .muted : .ok } ?? .ok,
                                              target: .file(review.url), review: review.summary))
        }
        for note in digest.wiki where note.at <= now && note.at >= oldest {
            let id = note.processing ? wikiLivePrefix + (note.event?.id ?? "\(note.seq)") : "wiki:\(note.seq)"
            line.earlier.append(TimelineEntry(id: id, time: note.at, title: note.text,
                                              tone: note.processing ? .running : note.declined ? .muted : .ok,
                                              target: wikiTarget(note)))
        }
        // 时刻落在今天之前的(前几天收录的投稿等)归到那一天,与往日存档合并
        var pastByDay = archive.filter { $0.key >= HomeDigest.dayString(oldest, calendar: calendar)
                                         && $0.key < HomeDigest.dayString(now, calendar: calendar) }
            // 记忆固结已停用:旧存档里那一行不再显示；已点过重试的往日报错卡由灰色记录接替
            .mapValues { entries in
                let entryIDs = Set(entries.map(\.id))
                return entries.filter { entry in
                    guard !entry.id.hasPrefix("memory:") else { return false }
                    if let failure = entry.failure, let time = entry.time {
                        let retryID = JobRetry.entryID(jobID: failure.jobID, failedAt: time)
                        if records[retryID] != nil || entryIDs.contains(retryID) { return false }
                    }
                    return true
                }.map(settledArchived)
            }
        line.earlier.removeAll { entry in
            guard let time = entry.time, time < startOfToday else { return false }
            if time >= oldest {
                let day = HomeDigest.dayString(time, calendar: calendar)
                var entries = pastByDay[day] ?? []
                entries.removeAll { $0.id == entry.id }
                entries.append(entry)
                pastByDay[day] = entries
            }
            return true
        }
        let order: (TimelineEntry, TimelineEntry) -> Bool = {
            ($0.time ?? .distantPast, $0.id) < ($1.time ?? .distantPast, $1.id)
        }
        line.past = pastByDay.compactMap { day, entries in
            guard !entries.isEmpty, let date = dayDate(day, calendar: calendar) else { return nil }
            return PastDay(day: day, date: date,
                           entries: groupWiki(entries.map { asCard($0, digest: digest) }.sorted(by: order)))
        }
        .sorted { $0.day < $1.day }
        line.earlier = groupWiki(line.earlier.map { asCard($0, digest: digest) }.sorted(by: order))
        if let lastVisit {
            if lastVisit < startOfToday,
               let first = line.past.lazy.compactMap({ day in
                   day.entries.first(where: { ($0.time ?? .distantPast) > lastVisit }).map { (day.day, $0.id) }
               }).first {
                line.pastFreshDay = first.0
                line.pastFreshID = first.1
                line.freshFrom = nil
            } else {
                line.freshFrom = line.earlier.firstIndex { ($0.time ?? .distantPast) > lastVisit }
            }
        } else {
            line.freshFrom = line.earlier.isEmpty ? nil : 0
        }
        return line
    }

    /// `yyyy-MM-dd` → 那天零点
    static func dayDate(_ day: String, calendar: Calendar = .current) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// 已经发生的条目(前几天与今天),写进往日存档用。前几天里没有时刻的只可能来自存档本身,
    /// 不再写回 —— 存档按时刻归天,没时刻的会被当成今天再归一次。
    /// 投稿卡拆回一份一条再存(存档格式不变),还在处理的投稿不存。
    var happened: [TimelineEntry] {
        let all = past.flatMap { $0.entries.filter { $0.time != nil } } + earlier.filter { $0.live != .queued }
        return all.flatMap { $0.batch ?? [$0] }.filter { !$0.id.hasPrefix(Self.wikiLivePrefix) }
    }

    /// 还在处理的投稿条目的 id 前缀(按投稿 id,处理完换成按事件序号的 `wiki:<seq>`)
    static let wikiLivePrefix = "wiki-live:"
    /// 相隔多久以内的相邻投稿合成一张卡
    static let wikiBatchGap: TimeInterval = 30 * 60

    /// 相邻的投稿(中间没有别的事、前后相隔不到 30 分钟)合成一张「知识库投稿」卡,挂在最后一份的时刻。
    /// 存档里一份一条,一天几十上百份投稿也只占几张卡。`entries` 按时刻升序。
    static func groupWiki(_ entries: [TimelineEntry]) -> [TimelineEntry] {
        var out: [TimelineEntry] = []
        var run: [TimelineEntry] = []
        func flush() {
            guard !run.isEmpty else { return }
            out.append(wikiBatch(run))
            run = []
        }
        for entry in entries {
            guard entry.id.hasPrefix("wiki:") || entry.id.hasPrefix(wikiLivePrefix) else {
                flush()
                out.append(entry)
                continue
            }
            if let previous = run.last?.time, let time = entry.time, time.timeIntervalSince(previous) > wikiBatchGap {
                flush()
            }
            run.append(entry)
        }
        flush()
        return out
    }

    private static func wikiBatch(_ run: [TimelineEntry]) -> TimelineEntry {
        let statuses = run.map { WikiEventText.cardLineStatus($0.title) }
        let busy = statuses.contains { $0 == .processing || $0 == .failed }
        let quiet = statuses.allSatisfy { $0 == .declined || $0 == .withdrawn }
        var entry = TimelineEntry(id: "wiki-batch:" + run[0].id, time: run.last?.time, title: "知识库投稿",
                                  detail: wikiBatchSummary(statuses), tone: busy ? .running : quiet ? .muted : .ok,
                                  target: .detail(.wikiSubmissions))
        entry.batch = run.reversed()
        return entry
    }

    /// 卡头那句汇总:「收进 3 份，1 份正在处理，1 份没纳入」
    static func wikiBatchSummary(_ statuses: [WikiEventText.CardLineStatus]) -> String {
        func count(_ match: (WikiEventText.CardLineStatus) -> Bool) -> Int { statuses.filter(match).count }
        let merged = count { $0 == .merged }
        let busy = count { $0 == .processing || $0 == .failed }
        let held = count { $0 == .held }
        let declined = count { $0 == .declined }
        let withdrawn = count { $0 == .withdrawn }
        var parts: [String] = []
        if merged > 0 { parts.append("收进 \(merged) 份") }
        if busy > 0 { parts.append("\(busy) 份正在处理") }
        if held > 0 { parts.append("\(held) 份等你确认") }
        if declined > 0 { parts.append("\(declined) 份没纳入") }
        if withdrawn > 0 { parts.append("\(withdrawn) 份撤回了") }
        return parts.joined(separator: "，")
    }

    /// 知识库事件点开看什么:收进来的资料直接看生成的那页,其余合并看全文改动,没纳入的看原因。
    static func wikiTarget(_ note: HomeDigest.WikiNote, root: String = WikiBridge.root) -> TimelineEntry.Target? {
        guard let event = note.event else { return nil }
        if note.processing { return .detail(.wikiSubmission(WikiSubmissionRef(event: event))) }
        let page = event.target.isEmpty ? nil : URL(fileURLWithPath: root).appendingPathComponent(event.target)
        if event.kind == "merged" {
            if event.op == "ingest", let page, FileManager.default.fileExists(atPath: page.path) { return .file(page) }
            return .detail(.wikiChange(WikiChangeRef(event: event, at: note.at)))
        }
        var sections: [PanelNotice.Section] = []
        if !event.reason.isEmpty { sections.append(.init(label: "原因", text: event.reason)) }
        if !event.summary.isEmpty, event.summary != event.reason { sections.append(.init(label: "投稿说的是", text: event.summary)) }
        if !event.target.isEmpty { sections.append(.init(label: "涉及页面", text: event.target)) }
        return .detail(.notice(PanelNotice(key: "wiki-event:\(event.seq)", title: note.text,
                                           subtitle: "\(PanelDetailFormat.time(note.at))，\(WikiEventText.who(event.agent))的投稿",
                                           sections: sections, file: page)))
    }

    /// `job-run:<id>`、`job-next:<id>` 里的任务 id
    static func jobID(_ item: TodayItem) -> String {
        item.id.split(separator: ":", maxSplits: 1).last.map(String.init) ?? item.id
    }

    /// 今天的安排点开看什么:定时任务看运行记录,自进化看今天关于你的变化,日历与提醒看时间。
    static func todayTarget(_ item: TodayItem, now: Date, calendar: Calendar) -> TimelineEntry.Target? {
        switch item.kind {
        case .job:
            return .detail(.job(id: jobID(item), title: item.title))
        case .evolve:
            return .detail(.profileChanges(day: HomeDigest.dayString(now, calendar: calendar)))
        case .event, .reminder:
            var when = item.allDay ? "全天" : item.time.map(PanelDetailFormat.time) ?? "今天"
            if let end = item.end, !item.allDay { when += " 至 " + PanelDetailFormat.time(end) }
            return .detail(.notice(PanelNotice(key: item.id, title: item.title,
                                               subtitle: item.kind == .event ? "日历" : "提醒事项",
                                               sections: [.init(label: "时间", text: when)])))
        }
    }

    /// 自进化那条画成卡片时的标题
    static let evolveCardTitle = "WAI 又加深了对你的了解"

    /// 卡片内容每次都从源头现算:自进化看当天的画像变化(`profile-history.jsonl`),回顾看那天的回顾文件。
    /// 往日存档里存的只是当时的样子 —— 加卡片之前存的没有内容,重写过的回顾存的是旧叙事 —— 有源头就以源头为准。
    static func asCard(_ entry: TimelineEntry, digest: HomeDigest) -> TimelineEntry {
        var entry = entry
        if entry.tone == .ok, case .detail(.profileChanges(let day))? = entry.target,
           let changes = digest.profileChanges[day], !changes.isEmpty {
            entry.title = evolveCardTitle
            entry.detail = nil
            entry.changes = changes
        }
        if entry.id.hasPrefix("review:"), let summary = digest.reviews[String(entry.id.dropFirst("review:".count))] {
            entry.review = summary
            entry.tone = summary.narrative == nil ? .muted : .ok
        }
        return entry
    }

    /// 回顾卡片的标题:「昨天的回顾」「11 月 13 日的回顾」
    static func reviewCardTitle(_ day: String, now: Date, calendar: Calendar = .current) -> String {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
            .map { HomeDigest.dayString($0, calendar: calendar) }
        if day == yesterday { return "昨天的回顾" }
        let parts = day.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let date = Int(parts[2]) else { return "每日回顾" }
        return "\(month) 月 \(date) 日的回顾"
    }

    static func reviewTitle(_ day: String, now: Date, calendar: Calendar = .current) -> String {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
            .map { HomeDigest.dayString($0, calendar: calendar) }
        if day == yesterday { return "昨天的回顾写好了" }
        let parts = day.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let date = Int(parts[2]) else { return "每日回顾写好了" }
        return "\(month) 月 \(date) 日的回顾写好了"
    }
}

extension HomeTimeline {
    /// 往日存档里还画着在跑的运行:那次早就不在跑了(还在跑的会被数据源里的同 id 条目盖掉)
    static func settledArchived(_ entry: TimelineEntry) -> TimelineEntry {
        guard entry.live != nil || entry.tone == .running else { return entry }
        var entry = entry
        entry.live = nil
        entry.tone = .muted
        entry.detail = "没跑完"
        return entry
    }
}
