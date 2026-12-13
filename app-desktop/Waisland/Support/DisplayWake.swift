import CoreGraphics

/// 屏幕醒着。合盖后 Mac 每隔十几分钟短暂唤醒一次(DarkWake,约二十秒,没有图形能力),分钟表这时也会走;
/// 在这种窗口里发模型请求,连接会被接下来的睡眠掐断,或者挂到下次开盖。要发请求的后台活先看这里。
enum DisplayWake {
    static var isAwake: Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsAsleep($0) == 0 }
    }
}
