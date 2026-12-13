import Foundation

/// 岛窗口的真实呈现阶段。业务层的 `Mode` 只表达最终目标，转场阶段由窗口层单独维护，
/// 避免在窗口尚未完成形变时就把重量级会话正文暴露出来。
enum IslandTransitionPhase: Equatable {
    case collapsed
    case expanding
    case expanded
    case collapsing
}

/// 可中断转场的纯状态机。每次改变目标都会生成新 token，旧动画 completion 因 token
/// 不匹配而失效，保证快速展开/收起时不会被过期回调反写成错误状态。
struct IslandTransitionState: Equatable {
    private(set) var phase: IslandTransitionPhase
    private(set) var generation: UInt64 = 0

    init(mode: IslandViewModel.Mode = .collapsed) {
        phase = mode == .expanded ? .expanded : .collapsed
    }

    var settledMode: IslandViewModel.Mode? {
        switch phase {
        case .collapsed: return .collapsed
        case .expanded: return .expanded
        case .expanding, .collapsing: return nil
        }
    }

    /// 请求新的目标态；同方向的重复请求保持幂等，反向请求生成新 token 并立即改写阶段。
    mutating func request(_ mode: IslandViewModel.Mode) -> UInt64? {
        switch (phase, mode) {
        case (.collapsed, .collapsed), (.collapsing, .collapsed),
             (.expanded, .expanded), (.expanding, .expanded):
            return nil
        case (_, .expanded):
            generation &+= 1
            phase = .expanding
            return generation
        case (_, .collapsed):
            generation &+= 1
            phase = .collapsing
            return generation
        }
    }

    /// 只接受当前代际的完成回调；返回 true 表示状态确实完成了一次有效推进。
    @discardableResult
    mutating func complete(token: UInt64, target: IslandViewModel.Mode) -> Bool {
        guard token == generation else { return false }
        switch (phase, target) {
        case (.expanding, .expanded):
            phase = .expanded
            return true
        case (.collapsing, .collapsed):
            phase = .collapsed
            return true
        default:
            return false
        }
    }

    /// 无动画启动、自检和几何重置使用同步落稳，不经过异步 completion。
    mutating func settle(_ mode: IslandViewModel.Mode) {
        generation &+= 1
        phase = mode == .expanded ? .expanded : .collapsed
    }
}
