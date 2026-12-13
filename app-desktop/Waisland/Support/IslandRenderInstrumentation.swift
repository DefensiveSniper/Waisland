import Foundation

/// 岛转场的确定性性能计数器。它不测易波动的绝对耗时，而是记录动画临界区内是否
/// 发生 Markdown 全文布局；理想生产路径中该值必须恒为 0。
@MainActor
enum IslandRenderInstrumentation {
    struct TransitionMetrics: Equatable {
        let markdownRenderCount: Int
        let markdownLayoutCount: Int
    }

    private(set) static var isTransitionActive = false
    private(set) static var lastTransition = TransitionMetrics(markdownRenderCount: 0,
                                                               markdownLayoutCount: 0)
    private static var markdownRenderCount = 0
    private static var markdownLayoutCount = 0

    /// 新转场开始时清零；快速反向会开启新的统计窗口并废弃上一段未完成数据。
    static func beginTransition() {
        isTransitionActive = true
        markdownRenderCount = 0
        markdownLayoutCount = 0
    }

    /// Markdown attributed string 即将重建时记数，覆盖解析/行内样式/缓存未命中的主线程工作。
    static func recordMarkdownRender() {
        guard isTransitionActive else { return }
        markdownRenderCount += 1
    }

    /// TextKit 即将执行同步全文布局时记数；非转场阶段零成本退出。
    static func recordMarkdownLayout() {
        guard isTransitionActive else { return }
        markdownLayoutCount += 1
    }

    /// 有效动画 completion 落稳后封存本次数据，供自检和 Instruments 对照。
    @discardableResult
    static func endTransition() -> TransitionMetrics {
        let metrics = TransitionMetrics(markdownRenderCount: markdownRenderCount,
                                        markdownLayoutCount: markdownLayoutCount)
        lastTransition = metrics
        isTransitionActive = false
        markdownRenderCount = 0
        markdownLayoutCount = 0
        return metrics
    }
}
