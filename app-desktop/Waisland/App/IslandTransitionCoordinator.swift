import AppKit

extension Notification.Name {
    /// 展开后查出会话区一行都没 realize；会话区据此整体重建。
    static let islandTranscriptNeedsRebuild = Notification.Name("wai.islandTranscriptNeedsRebuild")
    /// 离屏快照用：会话区滚到最顶（含翻阅提示行）。
    static let islandTranscriptScrollToTop = Notification.Name("wai.islandTranscriptScrollToTop")
    /// 会话区滚到某条消息(object = 消息 UUID),任务卡「定位」用。
    static let islandTranscriptRevealMessage = Notification.Name("wai.islandTranscriptRevealMessage")
}

/// 统一管理面板 frame 动画、正文显隐、焦点和快速反向。所有窗口几何动画只经过
/// 这一入口，避免多个 `NSAnimationContext` 同时争抢 frame。
@MainActor
final class IslandTransitionCoordinator {
    private let panel: IslandPanel
    private let contentView: IslandContentView
    private unowned let viewModel: IslandViewModel
    private var state: IslandTransitionState
    private var desiredMode: IslandViewModel.Mode
    private var animationSerial: UInt64 = 0
    private var activeTargetFrame: NSRect?

    var animationsEnabled = true
    var phase: IslandTransitionPhase { state.phase }

    init(panel: IslandPanel, contentView: IslandContentView, viewModel: IslandViewModel) {
        self.panel = panel
        self.contentView = contentView
        self.viewModel = viewModel
        state = IslandTransitionState(mode: viewModel.mode)
        desiredMode = viewModel.mode
    }

    /// 应用最新的收束/展开 frame。模式变化走正文隔离转场；同模式的高度变化仍可动画，
    /// 但展开 Host 会先一次性设置到最终尺寸，因此 Markdown 宽度不会随帧变化。
    func apply(mode: IslandViewModel.Mode,
               collapsedFrame: NSRect,
               expandedFrame: NSRect,
               animated: Bool) {
        contentView.updateStableSizes(collapsed: collapsedFrame.size, expanded: expandedFrame.size)
        let targetFrame = mode == .expanded ? expandedFrame : collapsedFrame

        if mode != desiredMode || state.settledMode != mode {
            desiredMode = mode
            if let token = state.request(mode) {
                beginModeTransition(to: mode, token: token, frame: targetFrame,
                                    collapsedFrame: collapsedFrame,
                                    expandedFrame: expandedFrame,
                                    animated: animated)
                return
            }
            if state.phase == .expanding || state.phase == .collapsing {
                guard activeTargetFrame != targetFrame else { return }
                restartCurrentTransition(to: targetFrame, animated: animated)
                return
            }
        }

        animateFrame(to: targetFrame, duration: animated && animationsEnabled ? 0.34 : 0) { }
    }

    /// 首次展示和无动画自检直接同步落稳，确保调用返回时 frame、内容与 phase 已一致。
    func settle(mode: IslandViewModel.Mode,
                collapsedFrame: NSRect,
                expandedFrame: NSRect) {
        stopAnimation()
        desiredMode = mode
        state.settle(mode)
        activeTargetFrame = nil
        contentView.updateStableSizes(collapsed: collapsedFrame.size, expanded: expandedFrame.size)
        commitFrame(mode == .expanded ? expandedFrame : collapsedFrame)
        revealStable(mode)
    }

    /// 已经处于稳定展开态时，召唤快捷键只需恢复窗口和输入焦点，不重复启动转场。
    func focusIfExpanded() {
        guard phase == .expanded else { return }
        contentView.focusComposer(in: panel)
    }

    /// 模式变化开始时立即隐藏两棵内容树，再启动纯外壳 frame 动画。
    private func beginModeTransition(to mode: IslandViewModel.Mode,
                                     token: UInt64,
                                     frame: NSRect,
                                     collapsedFrame: NSRect,
                                     expandedFrame: NSRect,
                                     animated: Bool) {
        contentView.showChromeOnly()
        panel.makeFirstResponder(nil)
        if mode == .collapsed { viewModel.resetHoveringForCollapse() }
        // ★ 别在这里预热展开正文(prepareExpandedContent):本函数在 `$mode` 的 willSet 里被调,
        // vm.mode 还是旧值,预热会把输入框按「收起态」(isActive=false → 不可编辑)布局掉,
        // 且 SwiftUI 认为这次更新已消化、之后不再刷新 —— 输入框点了没反应也打不了字。
        // 预热留在 revealStable(此时 mode 已落定)。
        activeTargetFrame = frame
        IslandRenderInstrumentation.beginTransition()
        let duration = transitionDuration(to: frame,
                                          collapsedFrame: collapsedFrame,
                                          expandedFrame: expandedFrame,
                                          animated: animated)
        animateFrame(to: frame, duration: duration) { [weak self] in
            guard let self,
                  self.desiredMode == mode,
                  self.state.complete(token: token, target: mode) else { return }
            IslandRenderInstrumentation.endTransition()
            self.revealStable(mode)
            self.activeTargetFrame = nil
        }
    }

    /// 转场过程中目标高度变化时，从当前 frame 重新驶向最新目标；正文仍保持隐藏。
    private func restartCurrentTransition(to frame: NSRect, animated: Bool) {
        let token = state.generation
        let mode = desiredMode
        activeTargetFrame = frame
        animateFrame(to: frame, duration: animated && animationsEnabled ? 0.34 : 0) { [weak self] in
            guard let self,
                  self.desiredMode == mode,
                  self.state.complete(token: token, target: mode) else { return }
            IslandRenderInstrumentation.endTransition()
            self.revealStable(mode)
            self.activeTargetFrame = nil
        }
    }

    /// 稳定态正文的统一收尾：露出、聚焦，并自检会话区是否空转。
    /// 收起期间 LazyVStack 可能一行都没 realize，此时只有整体重建能把行拉回来。
    private func revealStable(_ mode: IslandViewModel.Mode) {
        if mode == .expanded { contentView.prepareExpandedContent() }
        contentView.showStable(mode: mode)
        guard mode == .expanded else { return }
        contentView.focusComposer(in: panel)
        let view = contentView
        // 布局落地后再刷：展开当帧滚动视图还没拿到最终几何。
        DispatchQueue.main.async { view.refreshTranscriptDisplay() }
        // 微滚推不动 SwiftUI 自己的可见区间；查出会话区空转就让它整体重建。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard view.transcriptBlankCheck() else { return }
            NotificationCenter.default.post(name: .islandTranscriptNeedsRebuild, object: nil)
        }
    }

    /// 按剩余几何距离折算反向动画时长，避免只展开少量后收回仍等待完整 0.34 秒。
    private func transitionDuration(to target: NSRect,
                                    collapsedFrame: NSRect,
                                    expandedFrame: NSRect,
                                    animated: Bool) -> TimeInterval {
        guard animated, animationsEnabled else { return 0 }
        let full = Self.frameDistance(collapsedFrame, expandedFrame)
        guard full > 0 else { return 0 }
        let ratio = min(1, max(0, Self.frameDistance(panel.frame, target) / full))
        return min(0.34, max(0.08, 0.34 * ratio))
    }

    /// 启动或同步完成一次 frame 变化；serial 保证被中断动画的旧 completion 无权改状态。
    private func animateFrame(to frame: NSRect, duration: TimeInterval,
                              completion: @escaping () -> Void) {
        stopAnimation()
        animationSerial &+= 1
        let serial = animationSerial

        guard duration > 0, panel.frame != frame else {
            commitFrame(frame)
            completion()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationSerial == serial else { return }
                self.commitFrame(frame)
                completion()
            }
        }
    }

    /// 立即落定 frame。必须经零时长 animator 而非裸 `setFrame`：裸 setFrame 不会终止在飞的
    /// animator 动画，旧动画会继续把窗口拖向旧目标，于是出现「展开尺寸的黑壳 + 收束胶囊」同框。
    private func commitFrame(_ frame: NSRect) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().setFrame(frame, display: true)
        }
    }

    /// 让当前动画的 completion 失效（旧回调不能再改 phase、Host 显隐或焦点）。在飞动画本身
    /// 由随后的 animator 提交接管——`animateFrame` 两条分支都走 animator，故不会有漏网的旧动画。
    private func stopAnimation() {
        animationSerial &+= 1
    }

    /// 用 origin 与 size 的欧氏距离衡量 frame 差异，作为快速反向时长的统一尺度。
    private static func frameDistance(_ lhs: NSRect, _ rhs: NSRect) -> CGFloat {
        let dx = lhs.origin.x - rhs.origin.x
        let dy = lhs.origin.y - rhs.origin.y
        let dw = lhs.width - rhs.width
        let dh = lhs.height - rhs.height
        return sqrt(dx * dx + dy * dy + dw * dw + dh * dh)
    }
}
