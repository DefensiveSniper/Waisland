import CoreGraphics
import Foundation

extension Notification.Name {
    /// Posted by the 显示 settings page when an island geometry offset changes, so
    /// the window controller can re-lay-out the collapsed bar immediately.
    static let islandGeometryChanged = Notification.Name("islandGeometryChanged")
    /// Posted by 通用 → 全屏时隐藏 so the window controller re-applies the panel's
    /// space/fullscreen collection behaviour.
    static let islandBehaviorChanged = Notification.Name("islandBehaviorChanged")
}

/// Live, user-tunable island geometry: the `Layout` constants plus the signed
/// offsets chosen in Settings → 显示 (clamped to their allowed ranges). Read these
/// in the window controller instead of `Layout` directly so the 显示 sliders take
/// effect without a relaunch.
enum IslandGeometry {
    static let posYRange: ClosedRange<Int> = -5...5
    static let wingRange: ClosedRange<Int> = -10...10
    static let heightRange: ClosedRange<Int> = -5...5

    private static func clamped(_ key: String, _ range: ClosedRange<Int>) -> CGFloat {
        CGFloat(min(range.upperBound, max(range.lowerBound, UserDefaults.standard.integer(forKey: key))))
    }

    /// Downward nudge of the collapsed bar from the screen's top edge (px).
    static var posY: CGFloat { clamped(SettingsKeys.islandPosY, posYRange) }
    /// Effective left wing width (logo + status), baseline `Layout.leftWing`.
    static var leftWing: CGFloat { max(0, Layout.leftWing + clamped(SettingsKeys.islandLeftDelta, wingRange)) }
    /// Effective right wing width (the eye), baseline `Layout.rightWing`.
    static var rightWing: CGFloat { max(0, Layout.rightWing + clamped(SettingsKeys.islandRightDelta, wingRange)) }
    /// Effective collapsed-bar height, baseline `Layout.collapsedHeight` (40).
    static var collapsedHeight: CGFloat { max(1, Layout.collapsedHeight + clamped(SettingsKeys.islandHeightDelta, heightRange)) }

    /// 展开态顶栏（品牌+状态 / 音效+新建+设置）的高度：与收束态胶囊同高，
    /// 保证展开/收束时左翼品牌位置无缝衔接；且不小于刘海高度，确保顶栏
    /// 始终盖满刘海行。视图（ExpandedView）、窗口（targetFrame）、快照渲染
    /// 都从这里取值，三处永远一致。
    static func titleBarHeight(notchHeight: CGFloat) -> CGFloat {
        max(collapsedHeight, notchHeight)
    }

    /// Tell the window controller to re-read these and re-layout the island now.
    static func notifyChanged() {
        NotificationCenter.default.post(name: .islandGeometryChanged, object: nil)
    }
}
