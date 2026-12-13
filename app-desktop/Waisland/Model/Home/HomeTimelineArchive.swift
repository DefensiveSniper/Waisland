import Combine
import Foundation

/// 首页时间线的往日存档:每天已经发生过的条目按天存一份(`~/.wai/home/timeline/yyyy-MM-dd.json`),
/// 首页往上翻能看到前 7 天,更早的删掉。
///
/// 各数据源只留最新状态 —— 工单只记最后一轮、自进化只记最近一次、日历与定时任务只取今天 ——
/// 往日的样子要靠这里留底。条目按自己的时刻归到那一天(没有时刻的归今天),同一条按 id 合并,新的覆盖旧的。
@MainActor
final class HomeTimelineArchive: ObservableObject {
    /// 离屏出图与单测写进临时目录,不碰用户真实的存档
    static let shared: HomeTimelineArchive = {
        if isSyncEnvironment {
            return HomeTimelineArchive(dir: FileManager.default.temporaryDirectory
                .appendingPathComponent("wai-home-timeline-\(UUID().uuidString)", isDirectory: true))
        }
        return HomeTimelineArchive()
    }()
    /// 保留天数(不含今天)
    nonisolated static let keepDays = 7

    private static var isSyncEnvironment: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["WAI_SNAPSHOT_DIR"] != nil || env["WAI_SNAPSHOT_ONLY"] != nil || NSClassFromString("XCTestCase") != nil
    }

    /// 后台首次读盘完成后递增,通知首页刷新往日时间线
    @Published private(set) var revision = 0

    private let dir: URL
    /// 写盘与删文件排成一队,同一天的两次写不会乱序落盘
    private let io = DispatchQueue(label: "wai.home.timeline-archive", qos: .utility)
    private var days: [String: [TimelineEntry]] = [:]
    private var loaded = false
    private var loadingTask: Task<Void, Never>?
    private var pendingRecords: [(entries: [TimelineEntry], now: Date, calendar: Calendar)] = []
    /// 上次写盘时每天条目的指纹;没变就不写
    private var signatures: [String: Int] = [:]
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(dir: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/home/timeline", isDirectory: true)) {
        self.dir = dir
    }

    /// 同步读盘(供离屏自检与测试显式刷新用)
    func refreshNow(now: Date = Date(), calendar: Calendar = .current) {
        loadSyncIfNeeded(now: now, calendar: calendar)
    }

    /// 今天之前、保留期内各天的存档条目,按天(`yyyy-MM-dd`)分组。
    func pastDays(now: Date, calendar: Calendar = .current) -> [String: [TimelineEntry]] {
        ensureLoaded(now: now, calendar: calendar)
        let today = HomeDigest.dayString(now, calendar: calendar)
        let oldest = Self.oldestKept(now: now, calendar: calendar)
        return days.filter { $0.key < today && $0.key >= oldest }
    }

    /// 按天合并已发生的条目，内容变化时写盘。
    func record(_ entries: [TimelineEntry], now: Date, calendar: Calendar = .current) {
        ensureLoaded(now: now, calendar: calendar)
        guard loaded else {
            pendingRecords.append((entries, now, calendar))
            return
        }
        applyRecord(entries, now: now, calendar: calendar)
    }

    private func applyRecord(_ entries: [TimelineEntry], now: Date, calendar: Calendar) {
        let today = HomeDigest.dayString(now, calendar: calendar)
        var grouped: [String: [TimelineEntry]] = [:]
        for entry in entries {
            let day = entry.time.map { HomeDigest.dayString($0, calendar: calendar) } ?? today
            guard day <= today else { continue }
            grouped[day, default: []].append(entry)
        }
        for (day, incoming) in grouped {
            var merged = Dictionary((days[day] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            for entry in incoming { merged[entry.id] = entry }
            let sorted = merged.values.sorted { ($0.time ?? .distantPast, $0.id) < ($1.time ?? .distantPast, $1.id) }
            var hasher = Hasher()
            for entry in sorted {
                hasher.combine(entry.id)
                hasher.combine(entry.title)
                hasher.combine(entry.detail)
                hasher.combine(entry.time)
            }
            let signature = hasher.finalize()
            guard signatures[day] != signature else { continue }
            signatures[day] = signature
            days[day] = sorted
            write(day, sorted)
        }
        prune(now: now, calendar: calendar)
    }

    // MARK: 读写

    private func ensureLoaded(now: Date, calendar: Calendar) {
        guard !loaded else { return }
        if Self.isSyncEnvironment {
            loadSyncIfNeeded(now: now, calendar: calendar)
        } else {
            startAsyncLoad(now: now, calendar: calendar)
        }
    }

    private func loadSyncIfNeeded(now: Date, calendar: Calendar) {
        guard !loaded else { return }
        loadingTask?.cancel()
        loadingTask = nil
        loaded = true
        let oldest = Self.oldestKept(now: now, calendar: calendar)
        days = Self.readDisk(dir: dir, oldest: oldest, decoder: decoder)
        drainPending()
    }

    private func startAsyncLoad(now: Date, calendar: Calendar) {
        guard !loaded, loadingTask == nil else { return }
        let dir = self.dir
        let oldest = Self.oldestKept(now: now, calendar: calendar)
        loadingTask = Task { [weak self] in
            let diskDays = await Task.detached(priority: .utility) {
                let d = JSONDecoder()
                d.dateDecodingStrategy = .iso8601
                return Self.readDisk(dir: dir, oldest: oldest, decoder: d)
            }.value
            guard let self, !self.loaded else { return }
            self.days = diskDays
            self.loaded = true
            self.loadingTask = nil
            self.drainPending()
            if !self.days.isEmpty {
                self.revision &+= 1
            }
        }
    }

    private func drainPending() {
        guard !pendingRecords.isEmpty else { return }
        let queued = pendingRecords
        pendingRecords.removeAll()
        for item in queued {
            applyRecord(item.entries, now: item.now, calendar: item.calendar)
        }
    }

    nonisolated private static func readDisk(dir: URL, oldest: String, decoder: JSONDecoder) -> [String: [TimelineEntry]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var result: [String: [TimelineEntry]] = [:]
        for file in files where file.pathExtension == "json" {
            let day = file.deletingPathExtension().lastPathComponent
            guard day >= oldest, let data = try? Data(contentsOf: file),
                  let entries = try? decoder.decode([TimelineEntry].self, from: data) else { continue }
            result[day] = entries
        }
        return result
    }

    private func write(_ day: String, _ entries: [TimelineEntry]) {
        guard let data = try? encoder.encode(entries) else { return }
        let url = dir.appendingPathComponent("\(day).json")
        let dir = self.dir
        io.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 超过保留期的天:内存里丢掉,盘上的文件删掉
    private func prune(now: Date, calendar: Calendar) {
        let oldest = Self.oldestKept(now: now, calendar: calendar)
        let stale = days.keys.filter { $0 < oldest }
        guard !stale.isEmpty else { return }
        for day in stale {
            days[day] = nil
            signatures[day] = nil
            let url = dir.appendingPathComponent("\(day).json")
            io.async { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// 等排队的写盘做完(离屏自检读回存档前用)
    func waitForWrites() { io.sync {} }

    nonisolated static func oldestKept(now: Date, calendar: Calendar) -> String {
        let start = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .day, value: -keepDays, to: start) ?? start
        return HomeDigest.dayString(oldest, calendar: calendar)
    }
}
