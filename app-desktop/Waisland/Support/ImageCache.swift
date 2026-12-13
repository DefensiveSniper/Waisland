import AppKit

/// 磁盘图片解码缓存(代码审查 2026-06-12)。
///
/// 附件缩略图等在 SwiftUI `body` / 计算属性里按路径反复 `NSImage(contentsOfFile:)`,
/// 每次 hover / 流式 / 滚动重渲染都会重新读盘+解码并阻塞主线程。按路径缓存解码结果即可。
/// 附件图片路径为 UUID 命名、内容不变,故按路径缓存安全(不存在同路径换内容的情况)。
enum ImageCache {
    private static let lock = NSLock()
    private static var trackedKeys = Set<String>()
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        // 常驻进程里无上限缓存会随"看几个图多的会话"挂住数百 MB(wai 截图 1568px,
        // 解码位图每张 4-6MB),NSCache 默认只在系统内存压力时才驱逐。
        // 以解码后的像素字节计 cost,封顶 ~128MB,超出按 LRU 逐出。
        c.totalCostLimit = 128 * 1024 * 1024
        return c
    }()

    static func image(atPath path: String) -> NSImage? {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache.setObject(img, forKey: key, cost: decodedCost(of: img))
        lock.withLock { _ = trackedKeys.insert(path) }
        return img
    }

    /// 按路径前缀清理已解码缓存，供用户主题包热重载刷新同名资源。
    static func remove(prefix: String) {
        let matched: [String] = lock.withLock {
            let hits = trackedKeys.filter { $0.hasPrefix(prefix) }
            for hit in hits { trackedKeys.remove(hit) }
            return Array(hits)
        }
        for path in matched {
            cache.removeObject(forKey: path as NSString)
        }
    }

    /// 解码位图的近似内存占用(RGBA 4 字节/像素);读不到像素尺寸按 1MB 保守计。
    private static func decodedCost(of image: NSImage) -> Int {
        let rep = image.representations.first
        let w = rep?.pixelsWide ?? Int(image.size.width)
        let h = rep?.pixelsHigh ?? Int(image.size.height)
        let bytes = w * h * 4
        return bytes > 0 ? bytes : (1 << 20)
    }

    static func image(at url: URL) -> NSImage? { image(atPath: url.path) }
}
