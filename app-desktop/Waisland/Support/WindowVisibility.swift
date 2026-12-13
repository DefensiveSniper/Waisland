import AppKit
import CoreGraphics

/// 判定「某个屏幕点此刻属于谁的窗口」，以及按 pid 找窗口。
///
/// **为什么是点命中测试而不是可见区差集**（2026-08-03 逆向上游后改）：
/// 上游 CUAService 用的是 AppKit 的 `windowNumberAtPoint:belowWindowWithWindowNumber:`
/// —— 光标本来就是一个「点」，问「这个点上最前面的窗口是谁」一次调用就够，答案永远新鲜。
/// 此前 wai 走的是「整窗矩形 − 遮挡矩形」的差集再做 mask，复杂度和出错面都大一个量级：
/// 先是 even-odd 填充在重叠遮挡下把奇偶翻回来（100% 被盖的窗口反而整个画出来），修成
/// 差集后又被程序坞那个 1800×1169 的全屏窗口判成「谁都不可见」。两轮都栽在同一件事上：
/// **拿几何去追一个本质上是 z 序的问题**。
enum WindowVisibility {

    /// 该屏幕点（AppKit 坐标：左下原点、全局）上最前面的**普通应用窗口**。
    /// 跳过自家窗口（叠层/岛面板）与非 0 层的 UI chrome（程序坞报的是全屏窗口，
    /// 菜单栏、别家悬浮层同理），它们不代表「用户看到的是那个 app」。
    static func topmostAppWindow(at point: NSPoint, excludingPID own: pid_t)
        -> (id: CGWindowID, pid: pid_t)?
    {
        var below = 0
        // 逐层往下钻，跳过自家与 chrome；给个上限防病态窗口栈把主线程卡住。
        for _ in 0..<16 {
            let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: below)
            guard number > 0 else { return nil }
            below = number
            guard let infos = CGWindowListCopyWindowInfo(
                    [.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]],
                  let info = infos.first,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            else { continue }
            if pid == own { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            return (CGWindowID(number), pid)
        }
        return nil
    }

    /// 该点此刻是否落在目标 app 上（目标不在最前、或被别的 app 压住 → false）。
    /// 叠层据此决定「画还是不画」，取代此前那套可见区裁剪。
    static func point(_ point: NSPoint, belongsTo pid: pid_t, excludingPID own: pid_t) -> Bool {
        topmostAppWindow(at: point, excludingPID: own)?.pid == pid
    }

    /// 该 pid 首个够大的在屏窗口(id + 边框，CG 全局系左上原点)。垂帘要按窗口抓帧，
    /// 角标要知道贴在哪个窗口的左上角。
    static func firstWindow(ofPID pid: pid_t) -> (id: CGWindowID, frame: CGRect)? {
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for info in infos {
            guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let r = rect(from: info[kCGWindowBounds as String]),
                  r.width >= 120, r.height >= 80
            else { continue }
            return (id, r)
        }
        return nil
    }

    /// 该窗口若仍在屏、且仍属于这个 pid,返回它的边框(CG 全局系左上原点)。
    ///
    /// 共享指示器要钉在**内核正在操作的那个窗口**上,而内核给的是一个 id:窗口可能已经关掉、
    /// 窗口号被别的 app 复用(盲信就把捕获流对到别人身上),也可能已被最小化/隐藏(SCK 的
    /// 在屏窗口列表里根本枚举不到,起流会失败、指示器反而不亮)。两种都在这里挡掉,让调用方
    /// 退回按 pid 挑一个。
    static func frame(ofWindow id: CGWindowID, ownedBy pid: pid_t) -> CGRect? {
        guard let infos = CGWindowListCopyWindowInfo(
                [.optionIncludingWindow], id) as? [[String: Any]],
              let info = infos.first,
              (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              let r = rect(from: info[kCGWindowBounds as String]),
              r.width >= 1, r.height >= 1
        else { return nil }
        return r
    }

    /// 单个窗口的边框(CG 全局系左上原点)。角标要按内核给的窗口 id 去对 AX 窗口。
    static func frame(ofWindow id: CGWindowID) -> CGRect? {
        guard let infos = CGWindowListCopyWindowInfo(
                [.optionIncludingWindow], id) as? [[String: Any]],
              let info = infos.first else { return nil }
        return rect(from: info[kCGWindowBounds as String])
    }

    /// `kCGWindowBounds` 的 CFDictionary 表示 → CGRect。
    private static func rect(from value: Any?) -> CGRect? {
        guard let v = value,
              CFGetTypeID(v as CFTypeRef) == CFDictionaryGetTypeID() else { return nil }
        var r = CGRect.zero
        return CGRectMakeWithDictionaryRepresentation((v as! CFDictionary), &r) ? r : nil
    }
}
