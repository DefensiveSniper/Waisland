import AppKit

extension SnapshotRenderer {
    /// 推理强度浮层(`effort-segment`):在一个仿输入框的窗口里,对一枚 effort 胶囊弹出真实浮层,
    /// 连同宿主窗口一起截图(看居中、间距与圆角);再出悬停 low 的图,最后模拟「按住 high 拖到最左
    /// 松手」,打印选择结果(应吸附到 default)。
    @MainActor
    static func snapshotEffortSegment(dir: URL) {
        guard wanted("effort-segment") else { return }
        let size = NSSize(width: 640, height: 220)
        let host = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                            backing: .buffered, defer: false)
        host.appearance = NSAppearance(named: .darkAqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1).cgColor
        let pill = NSTextField(labelWithString: "high")
        pill.font = .systemFont(ofSize: 12, weight: .medium)
        pill.alignment = .center
        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        pill.layer?.cornerRadius = 13
        pill.frame = NSRect(x: 380, y: 24, width: 52, height: 26)
        root.addSubview(pill)
        host.contentView = root
        // 放在主屏可见区里(浮层按屏幕边界夹位置),只是不前置给人看
        let screen = NSScreen.main?.visibleFrame ?? .zero
        host.setFrameOrigin(NSPoint(x: screen.minX + 40, y: screen.minY + 40))
        host.alphaValue = 1
        host.orderBack(nil)
        defer { host.orderOut(nil) }

        var picked: [String] = []
        EffortPopover.present(from: pill, current: "high") { picked.append($0) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        guard let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible
                                                       && $0.level.rawValue >= NSWindow.Level.popUpMenu.rawValue }),
              let segments = findSegments(in: panel.contentView) else {
            print("effort-segment: 浮层没出来"); return
        }
        let panelFrame = panel.frame, pillFrame = host.convertToScreen(pill.convert(pill.bounds, to: nil))
        print(String(format: "effort-segment: 浮层中心 %.1f, 胶囊中心 %.1f, 间距 %.1f",
                     panelFrame.midX, pillFrame.midX, panelFrame.minY - pillFrame.maxY))

        // 把宿主窗口与浮层的图层按屏幕位置叠在一起画(系统截图要录屏权限;玻璃底的背景模糊画不出来,
        // 只看几何:居中、间距、外框与档位条是否同心)
        func capture(_ name: String) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
            let union = panelFrame.union(host.frame).insetBy(dx: -10, dy: -10)
            let scale: CGFloat = 2
            guard let ctx = CGContext(data: nil, width: Int(union.width * scale), height: Int(union.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.scaleBy(x: scale, y: scale)
            // 宿主:整窗内容图层(左下原点,与 CGContext 一致)
            if let layer = host.contentView?.layer {
                ctx.saveGState()
                ctx.translateBy(x: host.frame.minX - union.minX, y: host.frame.minY - union.minY)
                layer.render(in: ctx)
                ctx.restoreGState()
            }
            // 浮层:玻璃底离屏画不出来,用同尺寸同圆角的底色代替,再画档位条图层
            let radius = EffortSegmentView.height / 2 + 6
            let box = panelFrame.offsetBy(dx: -union.minX, dy: -union.minY)
            let path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.addPath(path); ctx.setFillColor(NSColor(srgbRed: 0.24, green: 0.24, blue: 0.25, alpha: 0.97).cgColor); ctx.fillPath()
            ctx.addPath(path); ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor); ctx.setLineWidth(1); ctx.strokePath()
            if let layer = segments.layer {
                let inWindow = segments.convert(segments.bounds, to: nil)
                ctx.saveGState()
                // 档位条是翻转视图(左上原点):平移到它在屏幕上的上沿再翻过来
                ctx.translateBy(x: panelFrame.minX + inWindow.minX - union.minX,
                                y: panelFrame.minY + inWindow.maxY - union.minY)
                ctx.scaleBy(x: 1, y: -1)
                layer.render(in: ctx)
                ctx.restoreGState()
            }
            guard let image = ctx.makeImage(),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
            try? png.write(to: dir.appendingPathComponent("\(name).png"))
        }
        capture("effort-segment")

        func event(_ type: NSEvent.EventType, x: CGFloat) -> NSEvent {
            let p = segments.convert(NSPoint(x: x, y: segments.bounds.midY), to: nil)
            return NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
                                      windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: 1)!
        }
        let segment = EffortSegmentView.segmentWidth
        segments.mouseMoved(with: event(.mouseMoved, x: segment * 1.5))
        capture("effort-segment-hover")

        segments.mouseDown(with: event(.leftMouseDown, x: segment * 3.5))
        segments.mouseDragged(with: event(.leftMouseDragged, x: segment * 1.5))
        segments.mouseDragged(with: event(.leftMouseDragged, x: -4))
        segments.mouseUp(with: event(.leftMouseUp, x: -4))
        print("effort-segment picked: \(picked.map { $0.isEmpty ? "default" : $0 })")
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        print("effort-segment: 选定后浮层\(panel.isVisible ? "仍在" : "已收起")")
    }

    private static func findSegments(in view: NSView?) -> EffortSegmentView? {
        guard let view else { return nil }
        if let hit = view as? EffortSegmentView { return hit }
        for sub in view.subviews { if let hit = findSegments(in: sub) { return hit } }
        return nil
    }
}
