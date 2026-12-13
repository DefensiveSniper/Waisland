import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 关键帧宫格:把一个 10 分钟窗口里的关键帧按时间顺序拼成一张图,连同对照表一起交给 rollup。
///
/// 后台摘要模型每张图按固定预算计 token,9 帧拼成一张只花一张的钱;每格保持原帧的分辨率
/// (约 1010 宽),模型才读得清小字。文件约定(都在 frames/ 下):
///   - `<ts>.jpg` + `<ts>.json`:FrameSensor 存的单帧与它的元数据(应用、窗口标题、时间)。
///   - `grid_<bucket>.jpg` + `grid_<bucket>.json`:拼好的宫格与对照表,json 最后落盘,
///     rollup 见到 json 才认这张宫格。
///
/// 只依赖 CoreGraphics/CoreText/ImageIO,不碰 App 状态,便于单独编译验证。
enum FrameGrid {
    static let bucketSeconds = 600
    static let maxCells = 9
    /// 版式:3×3 时画布约 3070×2167。格宽与原帧长边相当,不缩小横向窗口,也从不放大。
    static let cellWidth = 1010
    static let imageHeight = 673
    static let labelHeight = 36
    static let gap = 10
    static let jpegQuality = 0.8

    /// 单帧附带的元数据,写在 `<ts>.json`。
    struct FrameMeta: Codable {
        let ts: Int
        let app: String
        let title: String
    }

    /// 对照表的一行。label 与标签条上画的字完全一致。
    struct Row: Codable {
        let n: Int
        let ts: Int
        let time: String
        let app: String
        let title: String
        let label: String
        let frame: String
    }

    struct Table: Codable {
        let bucket: Int
        let grid: String
        let frames: [Row]
    }

    static func sidecarURL(for jpg: URL) -> URL {
        jpg.deletingPathExtension().appendingPathExtension("json")
    }

    static func writeSidecar(_ meta: FrameMeta, beside jpg: URL) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: sidecarURL(for: jpg), options: .atomic)
    }

    /// 为已经关闭的窗口补拼宫格:窗口结束超过 `settle` 秒(给异步写帧留余量)、至少 2 帧、
    /// 还没拼过。帧传感器在换桶时调,rollup 启动前岛也调一次,空闲或重启都不会漏。
    static func composePending(in dir: URL, now: Date = Date(), settle: TimeInterval = 30) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        var buckets: [Int: [Int]] = [:]
        for name in names where name.hasSuffix(".jpg") {
            guard let ts = Int(name.dropLast(4)) else { continue }
            buckets[ts / bucketSeconds * bucketSeconds, default: []].append(ts)
        }
        let closedBefore = Int(now.timeIntervalSince1970 - settle)
        for (bucket, stamps) in buckets where bucket + bucketSeconds <= closedBefore && stamps.count >= 2 {
            let table = dir.appendingPathComponent("grid_\(bucket).json")
            guard !FileManager.default.fileExists(atPath: table.path) else { continue }
            compose(bucket: bucket, stamps: stamps.sorted(), in: dir)
        }
    }

    private static func compose(bucket: Int, stamps: [Int], in dir: URL) {
        var rows: [Row] = []
        var images: [CGImage] = []
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        for ts in stamps.prefix(maxCells) {
            let jpg = dir.appendingPathComponent("\(ts).jpg")
            guard let source = CGImageSourceCreateWithURL(jpg as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let meta = (try? Data(contentsOf: sidecarURL(for: jpg)))
                .flatMap { try? JSONDecoder().decode(FrameMeta.self, from: $0) }
            let n = rows.count + 1
            let time = clock.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
            let app = (meta?.app).flatMap { $0.isEmpty ? nil : $0 } ?? "?"
            rows.append(Row(n: n, ts: ts, time: time, app: app, title: meta?.title ?? "",
                            label: "\(n) · \(time) · \(app)", frame: jpg.lastPathComponent))
            images.append(image)
        }
        guard rows.count >= 2, let grid = render(images: images, labels: rows.map(\.label)),
              let jpeg = encodeJPEG(grid, quality: jpegQuality) else { return }
        let name = "grid_\(bucket).jpg"
        let table = Table(bucket: bucket, grid: name, frames: rows)
        guard let json = try? JSONEncoder().encode(table) else { return }
        do {
            try jpeg.write(to: dir.appendingPathComponent(name), options: .atomic)
            try json.write(to: dir.appendingPathComponent("grid_\(bucket).json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// 按时间顺序从左到右、从上到下排;不足 9 帧时列数与行数随帧数收缩,格子尺寸不变。
    static func render(images: [CGImage], labels: [String]) -> CGImage? {
        let count = min(images.count, labels.count)
        guard count > 0 else { return nil }
        let cols = min(3, count)
        let rows = (count + 2) / 3
        let cellHeight = labelHeight + imageHeight
        let width = gap + cols * (cellWidth + gap)
        let height = gap + rows * (cellHeight + gap)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        // 中灰缝隙:深色窗口之间也分得开。
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0..<count {
            let x = gap + (index % 3) * (cellWidth + gap)
            let top = gap + (index / 3) * (cellHeight + gap)          // 自上而下
            // CG 原点在左下角,换算一次。
            let labelRect = CGRect(x: x, y: height - top - labelHeight, width: cellWidth, height: labelHeight)
            let imageRect = CGRect(x: x, y: height - top - cellHeight, width: cellWidth, height: imageHeight)
            ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
            ctx.fill(labelRect)
            drawLabel(ctx, labels[index], in: labelRect)
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(imageRect)
            let image = images[index]
            let scale = min(1, min(imageRect.width / CGFloat(image.width),
                                   imageRect.height / CGFloat(image.height)))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            ctx.draw(image, in: CGRect(x: imageRect.midX - w / 2, y: imageRect.midY - h / 2,
                                       width: w, height: h))
        }
        return ctx.makeImage()
    }

    private static func drawLabel(_ ctx: CGContext, _ text: String, in rect: CGRect) {
        let size = rect.height * 0.66
        let font = CTFontCreateWithName("PingFang SC" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                CGColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        ctx.saveGState()
        ctx.clip(to: rect)                                            // 应用名过长时裁掉,不压到画面
        ctx.textPosition = CGPoint(x: rect.minX + rect.height * 0.35, y: rect.minY + rect.height * 0.27)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
