import Foundation

/// 仅在桌面进程中保留近期操作。面板可以共享，历史和等待结果始终按会话分开。
@MainActor
final class InternalRollContext {
    struct Snapshot: Sendable {
        let application: String
        let untrusted: String
    }

    enum Object: Hashable, Sendable {
        case web(UUID, origin: String, document: Int)
        case file(URL)
        case terminal(UUID)
        case space(String)
    }

    enum Source: String { case user, wai, system }
    enum Action: String { case focus, input, click, navigation, download, save, move, remove, command, state, result }

    struct Entry {
        let chat: UUID
        let tab: UUID?
        let object: Object?
        let source: Source
        let action: Action
        let time: Date
        let summary: String

        func description(at now: Date) -> String {
            "[\(max(0, Int(now.timeIntervalSince(time))))s ago · \(source.rawValue).\(action.rawValue)] \(summary)"
        }
    }

    weak var panel: RightPanelModel?
    weak var center: SessionCenter?
    weak var focusedChat: ChatSession?
    private(set) var entries: [Entry] = []
    let checks = PanelObjectChecks()
    var links: [Link] = []
    var changes: [UUID: [Entry]] = [:]
    var deliveries: [UUID: Task<Void, Never>] = [:]
    private var downloads: [(UUID, Date)] = []
    private var suggestedAt: Date?
    var onWaiting: ((UUID, Bool) -> Void)?
    var waits: [UUID: Pending] = [:]

    func viewer(in scope: RightPanelModel.Scope) -> ChatSession? {
        guard let chat = focusedChat ?? center?.mainChat else { return nil }
        switch scope {
        case .shared: return chat.role == .main || chat.role == .side ? chat : nil
        case .research(let run): return chat.role == .research && chat.researchRunID == run ? chat : nil
        }
    }

    @discardableResult
    func record(_ summary: String, tab: UUID?, for chat: UUID, now: Date = Date(),
                object: Object? = nil, source: Source = .user, action: Action = .focus) -> Entry? {
        let value = String((tab.map { BrowserTools.masked(summary, tab: $0) } ?? summary).prefix(480))
        if let last = entries.last, last.tab == tab, last.chat == chat, last.summary == value,
           last.object == object, last.source == source, last.action == action,
           now.timeIntervalSince(last.time) < 2 { return nil }
        let event = Entry(chat: chat, tab: tab, object: object, source: source, action: action, time: now, summary: value)
        entries.append(event)
        if entries.count > 64 { entries.removeFirst(entries.count - 64) }
        return event
    }

    func recent(for chat: UUID, tab: UUID? = nil, object: Object? = nil, now: Date = Date()) -> [String] {
        entries.filter { entry in
            guard entry.chat == chat, now.timeIntervalSince(entry.time) < 900 else { return false }
            if let object, entry.object == object { return true }
            if let tab { return entry.tab == tab }
            return object == nil
        }.suffix(10).map { $0.description(at: now) }
    }

    func forget(_ chat: UUID) {
        checks.forget(chat)
        TerminalTools.forget(chat)
        endParticipation(chat)
        entries.removeAll { $0.chat == chat }
        downloads.removeAll { $0.0 == chat }
    }

    /// 只把宿主统计的数量送入只读信号，文件路径留在原会话的外部数据里。
    func downloaded(by chat: UUID, now: Date = Date()) {
        guard let center, center.mainChat.id == chat, ObservationSignals.enabled else { return }
        downloads.removeAll { now.timeIntervalSince($0.1) > 180 }
        downloads.append((chat, now))
        guard downloads.count >= 3, suggestedAt.map({ now.timeIntervalSince($0) >= 180 }) ?? true else { return }
        suggestedAt = now
        center.handleSignals([ObservationSignal(downloadCount: downloads.count, now: now)])
        downloads.removeAll()
    }
}

extension RightPanelModel {
    func context(for chat: ChatSession, target: String? = nil) -> InternalRollContext.Snapshot? {
        guard chat.role == .main || chat.role == .side || chat.role == .research else { return nil }
        let visible = accepts(chat) && roll.viewer(in: activeScope)?.id == chat.id
        let selected = visible && !isCollapsed ? selectedTab : nil
        if let target, target.hasPrefix("/") {
            let url = URL(fileURLWithPath: target).standardizedFileURL
            guard accepts(chat), roll.checks.knows(url, chat: chat.id) else { return nil }
            let status = roll.checks.describe(url, for: chat.id, query: .path)
            let recent = roll.recent(for: chat.id, object: .file(url))
            return .init(application: "本会话已接触的文件 · \(status)",
                         untrusted: ([url.path] + recent).joined(separator: "\n"))
        }
        var object: InternalRollContext.Object?
        let item = target == nil ? selected : (accepts(chat) ? tabs.first { objectName($0) == target } : nil)
        if let target {
            if target.hasPrefix("space-") {
                let id = String(target.dropFirst(6))
                guard SpaceLibrary.isValidID(id) else { return nil }
                object = .space(id)
            } else if let item {
                if case .file(let url) = item.kind { object = .file(url.standardizedFileURL) }
            } else { return nil }
        }
        let history = roll.recent(for: chat.id, tab: target == nil ? nil : item?.id, object: object)
        if target != nil, !visible {
            guard !history.isEmpty else { return nil }
            return .init(application: "本会话的近期记录，当前面板属于其他会话。", untrusted: history.joined(separator: "\n"))
        }
        var host: [String] = []
        var data: [String] = []
        if let item, let name = objectName(item) {
            let focus = item.id == selected?.id ? "当前" : "查询"
            switch item.kind {
            case .web(let url):
                host.append("\(focus)网页 \(name) · \(item.browserControl.label ?? "空闲")")
                data.append("\(name) \(url.host ?? "") \(BrowserTools.masked(item.displayName, tab: item.id).prefix(128))")
            case .file(let url):
                data.append("\(name) \(url.path)")
                let status = roll.checks.describe(url.standardizedFileURL, for: chat.id, query: target == nil ? .summary : .tab)
                host.append("\(focus)文件 \(name) · \(status)" + (item.isDirty ? " 有未保存修改" : ""))
            case .terminal:
                host.append("\(focus)终端 \(name)")
                let session = terminalSession(for: item, startImmediately: false)
                let location = TerminalTools.observe(session, for: chat.id)
                data.append("\(name) 目录 \(location?.directory.path ?? "当前无法核对")")
            default: break
            }
        }
        for pending in roll.waits.values where pending.chat == chat.id && (target == nil || pending.tab == item?.id) {
            host.append("等待 \(pending.label) · \(pending.id.uuidString)")
        }
        data += history
        guard !host.isEmpty || !data.isEmpty else { return nil }
        return .init(application: (["内置面板操作摘要。仅作上下文，执行前核对对象、版本和已有授权。"] + host).joined(separator: "\n"),
                     untrusted: data.joined(separator: "\n"))
    }

    func objectName(_ tab: RightPanelTab) -> String? {
        switch tab.kind {
        case .web: BrowserTools.label(for: tab.id)
        case .file: "f-" + tab.id.uuidString
        case .terminal: TerminalTools.label(for: tab.id)
        default: nil
        }
    }
}
