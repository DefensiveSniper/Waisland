import AppKit

/// 在「教我做」视觉关键帧上画出**用户做了什么**（L2 · 非 AX 视觉操作轨迹）。
///
/// 整窗图给上下文、标记（红圈=点击点 / 箭头=拖拽·滚动方向）给 grounding —— 模型不必从一张无标记
/// 图里猜"到底点了哪"。**不在图上标步骤号**（关键帧序 ≠ 轨迹步号），图与步骤的关联由蒸馏侧的**交错**
/// （图紧跟其步骤文字）保证。敏感输入不渲染任何键入文本（掩码在录制层已做）。
enum VisualTraceRenderer {

    /// 一次动作在关键帧上的标记。点均为**屏幕全局坐标**（左上原点、点），渲染时映射进图像。
    /// Phase 1 只标鼠标/滚动动作；**非 AX 应用的纯键盘输入**（焦点已在输入框、直接打字）无视觉帧——
    /// 打字没有屏幕落点、非 AX 下也拿不到焦点位置，留待 Phase 2（据前一次点击帧或输入区视觉定位）补。
    enum Marker {
        case click(CGPoint)
        case drag(from: CGPoint, to: CGPoint)
        case scroll(at: CGPoint, direction: String)   // up / down / left / right
    }

    /// 输出宽度上限（px）：整窗 Retina 图对模型是浪费（token）、对同步渲染是负担；降到这个宽度足够
    /// 模型看清界面。同时也压小了发给（可能远程的）模型的像素量。
    private static let maxOutputWidth = 1600

    /// 不在图上标步骤号：关键帧序号 ≠ 轨迹步号（轨迹还数 AX 富步/合并输入），标了会对不上；图与步骤的
    /// 关联由蒸馏侧的**交错**（图紧跟其步骤文字）保证，标记只负责标出「操作点在哪」。
    @discardableResult
    static func render(base: CGImage, windowRect: CGRect, marker: Marker, to url: URL) -> Bool {
        guard base.width > 0, base.height > 0, windowRect.width > 1 else { return false }
        let w = min(base.width, maxOutputWidth)                        // 降采样到上限
        let h = max(1, Int(CGFloat(base.height) * CGFloat(w) / CGFloat(base.width)))
        let scale = CGFloat(w) / windowRect.width   // 输出图像像素 / 屏幕点（映射与画元都按它）
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))   // 底图缩放铺满，右侧朝上

        // 屏幕点 → context 点：context 原点在左下，故 y 翻转（height - 距顶距离）。
        func map(_ s: CGPoint) -> CGPoint {
            CGPoint(x: (s.x - windowRect.minX) * scale,
                    y: CGFloat(h) - (s.y - windowRect.minY) * scale)
        }
        let accent = CGColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)   // 醒目红
        let lw = max(2.5, scale * 2)
        ctx.setStrokeColor(accent)
        ctx.setFillColor(accent)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)

        switch marker {
        case .click(let c):
            ring(ctx, at: map(c), r: 16 * scale, lw: lw, accent: accent)
        case .drag(let a, let b):
            ring(ctx, at: map(a), r: 9 * scale, lw: lw, accent: accent)
            arrow(ctx, from: map(a), to: map(b), lw: lw)
        case .scroll(let at, let dir):
            scrollArrow(ctx, at: map(at), dir: dir, scale: scale, lw: lw)
        }

        guard let out = ctx.makeImage() else { return false }
        return writePNG(out, to: url)
    }

    /// 存一张**无标记**的帧（「操作后」结果态：没有操作点要标，只降采样 + 编码落盘）。成功 true。
    @discardableResult
    static func renderPlain(base: CGImage, to url: URL) -> Bool {
        guard base.width > 0, base.height > 0 else { return false }
        let w = min(base.width, maxOutputWidth)
        let h = max(1, Int(CGFloat(base.height) * CGFloat(w) / CGFloat(base.width)))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return false }
        return writePNG(out, to: url)
    }

    // MARK: - 画元

    /// 空心圆环 + 圆心点（醒目、不遮住目标本身）。
    private static func ring(_ ctx: CGContext, at c: CGPoint, r: CGFloat, lw: CGFloat, accent: CGColor) {
        ctx.setStrokeColor(accent)
        ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.setFillColor(accent)
        let dot = max(2, r * 0.18)
        ctx.fillEllipse(in: CGRect(x: c.x - dot, y: c.y - dot, width: dot * 2, height: dot * 2))
    }

    /// 起点→终点的箭头（拖拽）。
    private static func arrow(_ ctx: CGContext, from a: CGPoint, to b: CGPoint, lw: CGFloat) {
        ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
        arrowhead(ctx, tip: b, from: a, size: lw * 5)
    }

    /// 方向短箭头（滚动）：以 `at` 为中心，朝 dir 画一段带箭头的线。
    private static func scrollArrow(_ ctx: CGContext, at c: CGPoint, dir: String, scale: CGFloat, lw: CGFloat) {
        let len = 34 * scale
        // 屏幕语义方向 → context 方向（context y 向上，故 "up" = +y）。
        let v: CGPoint = {
            switch dir {
            case "up": return CGPoint(x: 0, y: len)
            case "down": return CGPoint(x: 0, y: -len)
            case "left": return CGPoint(x: -len, y: 0)
            default: return CGPoint(x: len, y: 0)   // right
            }
        }()
        let tail = CGPoint(x: c.x - v.x / 2, y: c.y - v.y / 2)
        let tip = CGPoint(x: c.x + v.x / 2, y: c.y + v.y / 2)
        ctx.move(to: tail); ctx.addLine(to: tip); ctx.strokePath()
        arrowhead(ctx, tip: tip, from: tail, size: lw * 5)
    }

    /// 在 `tip` 处画朝向（从 `from` 指来）的实心箭头。
    private static func arrowhead(_ ctx: CGContext, tip: CGPoint, from: CGPoint, size: CGFloat) {
        let ang = atan2(tip.y - from.y, tip.x - from.x)
        let a1 = ang + .pi * 5 / 6
        let a2 = ang - .pi * 5 / 6
        ctx.move(to: tip)
        ctx.addLine(to: CGPoint(x: tip.x + cos(a1) * size, y: tip.y + sin(a1) * size))
        ctx.addLine(to: CGPoint(x: tip.x + cos(a2) * size, y: tip.y + sin(a2) * size))
        ctx.closePath()
        ctx.fillPath()
    }

    private static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true) } catch {}
        return (try? data.write(to: url)) != nil
    }
}
