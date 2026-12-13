import Foundation

/// 知识库里等你决定收不收的投稿。侧边栏「首页」的等你数与首页「等你处理」共用这一份,两处数字一致。
/// 启动时读一次,之后知识库来了新事件、或首页定时刷新时再读。
@MainActor
final class WikiHeldQueue: ObservableObject {
    struct Sources {
        var load: @MainActor () async -> [WikiBridge.HeldItem]
        /// 收录一条投稿,成功返回 true
        var approve: @MainActor (String) async -> Bool
        /// 不收录一条投稿,成功返回 true
        var reject: @MainActor (String) async -> Bool = { _ in false }

        static let live = Sources(
            load: {
                guard let status = await WikiBridge.status(), status.enabled else { return [] }
                return await WikiBridge.held()
            },
            approve: { id in
                let ok = await WikiBridge.run(["approve", id]) != nil
                WikiEventFeed.shared.poll()
                if ok { WikiTickScheduler.shared.kick(after: 5) }
                return ok
            },
            reject: { id in
                let out = await WikiBridge.run(["reject", id, "--reason", "用户在首页点了不收录"])
                WikiEventFeed.shared.poll()
                guard let data = out?.data(using: .utf8),
                      let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return result["ok"] as? Bool == true
            })

        /// 离屏截图与测试用:固定一份列表,收录总是失败
        static func fixed(_ items: [WikiBridge.HeldItem]) -> Sources {
            Sources(load: { items }, approve: { _ in false })
        }
    }

    @Published private(set) var items: [WikiBridge.HeldItem]
    /// 「先放着」:本次运行内不再算进等你,投稿本身留在队列
    @Published private(set) var deferred: Set<String> = []
    @Published private(set) var approving: Set<String> = []

    private let sources: Sources
    private var loading: Task<Void, Never>?
    private var loadAgain = false
    private var observer: NSObjectProtocol?

    init(sources: Sources? = nil, items: [WikiBridge.HeldItem] = []) {
        self.sources = sources ?? .live
        self.items = items
    }

    /// app 启动时调:读一次,之后知识库每来一批事件就重读。
    func start() {
        refresh()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .wikiEventsDidArrive, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// 正在读时再要一次,读完补读一轮,不并发起子进程。
    func refresh() {
        guard loading == nil else { loadAgain = true; return }
        loading = Task { [weak self] in
            guard let self else { return }
            let next = await sources.load()
            if next != items { items = next }
            loading = nil
            if loadAgain {
                loadAgain = false
                refresh()
            }
        }
    }

    func deferItem(_ id: String) {
        deferred.insert(id)
    }

    /// 不收录:投稿记成「用户没有批准」,移出暂扣
    func reject(_ id: String) {
        guard !approving.contains(id) else { return }
        approving.insert(id)
        Task {
            if await sources.reject(id) { items.removeAll { $0.id == id } }
            approving.remove(id)
            refresh()
        }
    }

    func approve(_ id: String) {
        guard !approving.contains(id) else { return }
        approving.insert(id)
        Task {
            if await sources.approve(id) { items.removeAll { $0.id == id } }
            approving.remove(id)
            refresh()
        }
    }
}
