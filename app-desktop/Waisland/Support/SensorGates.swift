import AppKit
import Carbon

/// 被动传感器共用的「内容采集暂停」判定（PRD A5/B1 与引擎推流三闸同一语义）：
/// 排除名单 app 前台 / 锁屏 / secure input 激活，命中任一即暂停一切**内容**采集
/// （音频转写、帧 OCR、关键帧、引擎喂流）。AX 骨架（ActivityObserver 的 app/标题）
/// 只受排除名单与 idle 约束，不走这里——排除语义必须全传感器一致，故收口单点。
enum SensorGates {
    /// 三闸合一：内容采集当前是否应暂停。
    @MainActor static func contentBlocked() -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        return ActivityObserver.isExcluded(front) || screenLocked() || IsSecureEventInputEnabled()
    }

    /// 锁屏判定（窗口服务器会话字典；无需额外 TCC）。
    static func screenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool)
            ?? ((dict["CGSSessionScreenIsLocked"] as? Int) == 1)
    }
}
