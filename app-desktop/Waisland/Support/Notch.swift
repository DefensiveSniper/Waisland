import AppKit

/// Notch geometry of a screen. On non-notched Macs `height` is the menu-bar
/// height and `width` is 0 (so callers can treat it as "no dead center").
extension NSScreen {
    /// How far down from the very top the usable display begins (notch / menu bar).
    var notchHeight: CGFloat {
        if safeAreaInsets.top > 0 { return safeAreaInsets.top }
        return max(0, frame.maxY - visibleFrame.maxY)
    }

    /// Width of the physical notch (the dead center region), 0 if there is none.
    var notchWidth: CGFloat {
        guard safeAreaInsets.top > 0 else { return 0 }
        let left = auxiliaryTopLeftArea?.width ?? 0
        let right = auxiliaryTopRightArea?.width ?? 0
        let w = frame.width - left - right
        return w > 1 ? w : 0
    }
}
