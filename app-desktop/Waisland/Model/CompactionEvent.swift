import Foundation

/// 上下文压缩任务的生命周期事件；同一事件类型同时供桥接层传递和会话状态行渲染。
enum CompactionEvent: Sendable, Equatable {
    case started
    case completed
    case failed(String)

    /// 是否已经到达不会再继续变化的终态。
    var isTerminal: Bool {
        switch self {
        case .started: return false
        case .completed, .failed: return true
        }
    }
}
