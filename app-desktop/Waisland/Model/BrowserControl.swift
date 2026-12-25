import Combine
import Foundation

/// 控制权只属于当前标签。每次交接都作废旧调用，包括仍在审批或等待 CDP 回包的动作。
@MainActor
final class BrowserControl {
    enum State: Equatable {
        case idle, reading, acting(String), controlled, held, waiting

        var label: String? {
            switch self {
            case .idle: nil
            case .reading: "WAI 正在查看"
            case .acting(let action): "WAI 正在" + action
            case .controlled: "WAI 正在操作此页"
            case .held: "你正在操作"
            case .waiting: "等你操作"
            }
        }

        var acting: Bool {
            if case .acting = self { return true }
            return self == .controlled
        }
    }

    @Published private(set) var state: State = .idle {
        didSet { if oldValue != state { onChange?(state) } }
    }
    var onChange: ((State) -> Void)?
    var onUse: ((UUID) -> Void)?
    var onHandBack: ((UUID) -> Void)?
    private var interrupted: UUID?
    var onStopWaiting: (() -> Void)?
    private(set) var epoch: UInt64 = 0
    var owner: UUID? { controllers.last }
    private(set) var needsRefresh = false
    private var controllers: [UUID] = []
    private var readers = Set<UUID>()
    private var waiting = false

    func check(_ ticket: UInt64) throws {
        try Task.checkCancellation()
        guard ticket == epoch, state != .held, !waiting else {
            throw BrowserTools.Failure(message: "用户已接管或正在操作此页。停止操作，已发出的请求请只读核对，勿重复提交。")
        }
        guard !needsRefresh else {
            throw BrowserTools.Failure(message: "交接后页面可能已变化，请先用 browser_snapshot 重新读取。")
        }
    }

    func refreshed(at ticket: UInt64) {
        if ticket == epoch, state != .held, !waiting { needsRefresh = false }
    }

    func begin(_ action: String?, caller: UUID) throws -> UInt64 {
        if let action {
            try check(epoch)
            controllers.removeAll { $0 == caller }
            controllers.append(caller)
            state = .acting(action)
        } else if state != .held && !waiting {
            readers.insert(caller)
            if state == .idle { state = .reading }
        }
        if state.acting || state == .reading { onUse?(caller) }
        return epoch
    }

    // 工具返回只收起具体动作，标签的控制权由回合收尾或用户交接释放。
    func finish(_ ticket: UInt64) {
        guard epoch == ticket, case .acting = state else { return }
        state = .controlled
    }

    private func clear() {
        readers.removeAll()
        controllers.removeAll()
        state = waiting ? .waiting : .idle
    }

    func endTurn(_ caller: UUID) {
        readers.remove(caller)
        // 多个会话先后操作同一页时，结束其中一轮只释放它自己的标识。
        let wasOwner = owner == caller
        controllers.removeAll { $0 == caller }
        if wasOwner {
            epoch &+= 1
            state = owner != nil ? .controlled : (readers.isEmpty ? .idle : .reading)
        } else if state == .reading && readers.isEmpty {
            state = .idle
        }
    }

    @discardableResult
    func takeOver() -> Bool {
        guard state.acting else { return false }
        epoch &+= 1
        readers.removeAll()
        needsRefresh = true
        interrupted = owner
        controllers.removeAll()
        state = .held
        return true
    }

    func handBack() {
        guard state == .held else { return }
        epoch &+= 1
        clear()
        if let interrupted { onHandBack?(interrupted) }
        interrupted = nil
    }

    func abandon(_ caller: UUID) {
        if interrupted == caller { interrupted = nil }
        endTurn(caller)
    }

    func setWaiting(_ active: Bool) {
        guard active != waiting else { return }
        waiting = active
        if active { needsRefresh = true; interrupted = nil }
        epoch &+= 1
        if state != .held { clear() }
    }
}

extension BrowserSession {
    /// 返回 true 时由宿主消费首次输入，防止接管点击落在提交按钮上。
    @discardableResult
    func userInput() -> Bool {
        agentInput = false
        let intercepted = control.takeOver()
        if intercepted { cdp.page.cancelConfirmation?() }
        onUserActivity?(intercepted)
        return intercepted
    }
}
