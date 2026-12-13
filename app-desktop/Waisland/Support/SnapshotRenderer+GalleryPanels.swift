import AppKit
import WebKit

/// README 图集里右侧面板的两张:Word 与 Excel 预览,以及在表格上框选后回复的动效。
/// 示例文档在仓库的图集夹具目录里,先拷到临时项目下再打开,路径条只露出项目内的几层。
extension SnapshotRenderer {
    @MainActor
    static func galleryDocuments(dir: URL) {
        guard wanted("gallery-docs") else { return }
        guard let folder = galleryDocsFolder() else { return }
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().deletingLastPathComponent()) }
        let restore = collapseFileList()
        defer { restore() }
        let size = CGSize(width: 560, height: 720)
        capturePanel(name: "gallery-docs-word", dir: dir, expectsWebView: true, settle: 1.6, size: size) { model in
            model.open(.file(folder.appendingPathComponent("发版说明.docx")))
        }
        capturePanel(name: "gallery-docs-excel", dir: dir, expectsWebView: true, settle: 1.6, size: size) { model in
            model.open(.file(folder.appendingPathComponent("预算.xlsx")))
        }
    }

    /// 打开框选,在表格上拖出一块,点「回复」展开气泡、写一句话
    @MainActor
    static func galleryMarquee(dir: URL) {
        guard wanted("gallery-marquee") else { return }
        guard let folder = galleryDocsFolder() else { return }
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().deletingLastPathComponent()) }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-marquee-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let restore = collapseFileList()
        defer { restore() }

        let center = SessionCenter(botCluster: BotCluster(directory: scratch))
        let model = RightPanelModel()
        // 面板只弱引用 surface,这里留住
        let surface = SurfaceState(center: center)
        let host = RightPanelNSView(model: model, surface: surface)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 450)
        let window = GalleryKeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        window.makeKey()
        defer { window.orderOut(nil) }

        model.open(.file(folder.appendingPathComponent("预算.xlsx")))
        let start = Date()
        while Date().timeIntervalSince(start) < 8 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            let pages = visibleWebViews(in: host)
            if Date().timeIntervalSince(start) > 1.6, !pages.isEmpty, pages.allSatisfy({ $0.url != nil && !$0.isLoading }) { break }
        }
        guard let tab = model.tabs.last, let page = visibleWebViews(in: host).first,
              let pageImage = takeSnapshot(of: page) else { return }
        model.fileSession(for: tab).marqueeOn = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let overlay = firstView(PreviewMarqueeOverlayNSView.self, in: host),
              let catcher = firstView(MarqueeCatcherView.self, in: overlay) else { return }

        // 框住「购物」「娱乐」两行的数字
        let box = catcher.bounds
        let from = CGPoint(x: box.minX + 106, y: box.minY + 110)
        let to = CGPoint(x: min(box.maxX - 12, box.minX + 494), y: box.minY + 153)
        let message = "购物超支了，帮我看看是哪几笔"
        var cursor = (point: CGPoint(x: box.midX + 120, y: box.maxY - 60), image: MarqueeArt.cursor)
        var pillCenter: CGPoint?
        var pillAt: Int?
        var clicked = false
        var typed = 0
        func point(_ p: CGPoint) -> NSPoint { catcher.convert(p, to: nil) }
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            let e = t * t * (3 - 2 * t)
            return CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
        }
        let approach = cursor.point
        recordFrames("gallery-marquee", dir: dir, count: 140) { index in
            switch index {
            case 0..<12:
                cursor.point = lerp(approach, from, CGFloat(index + 1) / 12)
            case 12:
                galleryMouse(.leftMouseDown, at: point(from), in: window)
            case 13..<31:
                cursor.point = lerp(from, to, CGFloat(index - 12) / 18)
                galleryMouse(.leftMouseDragged, at: point(cursor.point), in: window)
            case 31:
                galleryMouse(.leftMouseUp, at: point(to), in: window)
            case 32...:
                if pillCenter == nil, let pill = firstView(named: "PageReplyPillButton", in: overlay), !pill.isHiddenOrHasHiddenAncestor {
                    pillCenter = pill.convert(CGPoint(x: pill.bounds.midX, y: pill.bounds.midY), to: catcher)
                    pillAt = index
                }
                guard let target = pillCenter, let pillAt else { return }
                if index < pillAt + 10 {
                    cursor.image = NSCursor.arrow
                    cursor.point = lerp(to, target, CGFloat(index - pillAt + 1) / 10)
                } else if index == pillAt + 12 {
                    galleryMouse(.leftMouseDown, at: point(target), in: window)
                    galleryMouse(.leftMouseUp, at: point(target), in: window)
                    clicked = true
                } else if index > pillAt + 22, (index - pillAt) % 2 == 0, typed < message.count,
                          let field = window.firstResponder as? NSTextView ?? firstView(NSTextView.self, in: overlay) {
                    if window.firstResponder !== field { window.makeFirstResponder(field) }
                    let next = message[message.index(message.startIndex, offsetBy: typed)]
                    field.insertText(String(next), replacementRange: field.selectedRange())
                    typed += 1
                }
            default:
                break
            }
        } render: {
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            func unflipped(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX, y: host.bounds.height - rect.maxY, width: rect.width, height: rect.height)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            pageImage.draw(in: unflipped(page.convert(page.bounds, to: host)))
            // 框和回复气泡画在图层上(含手动加的 CAShapeLayer),cacheDisplay 截不到,直接渲染图层树
            if let layer = overlay.layer, let context = NSGraphicsContext.current?.cgContext {
                let area = unflipped(overlay.convert(overlay.bounds, to: host))
                context.saveGState()
                context.translateBy(x: area.minX, y: area.maxY)
                context.scaleBy(x: 1, y: -1)
                layer.render(in: context)
                context.restoreGState()
            }
            if !clicked {
                let image = cursor.image.image
                let tip = catcher.convert(cursor.point, to: host)
                let hot = cursor.image.hotSpot
                image.draw(in: unflipped(CGRect(x: tip.x - hot.x, y: tip.y - hot.y,
                                                width: image.size.width, height: image.size.height)))
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
    }

    /// 收起文件标签右边的文件列表,预览占满宽度;返回还原用的闭包
    private static func collapseFileList() -> () -> Void {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: FileTabNSView.listCollapsedKey)
        defaults.set(true, forKey: FileTabNSView.listCollapsedKey)
        return { defaults.set(saved, forKey: FileTabNSView.listCollapsedKey) }
    }

    /// 两份示例文档拷进临时项目的 `aurora/docs/`,返回这个文件夹
    private static func galleryDocsFolder() -> URL? {
        let source = URL(fileURLWithPath: AppPaths.devRoot).appendingPathComponent("tools/gallery/fixtures")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-gallery-docs-\(UUID().uuidString)/aurora/docs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in ["发版说明.docx", "预算.xlsx"] {
                try FileManager.default.copyItem(at: source.appendingPathComponent(name),
                                                 to: folder.appendingPathComponent(name))
            }
            return folder
        } catch {
            FileHandle.standardError.write("gallery: 示例文档不可用 \(error)\n".data(using: .utf8)!)
            return nil
        }
    }

    @MainActor
    private static func galleryMouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        window.sendEvent(event)
    }

    @MainActor
    private static func firstView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { firstView(type, in: $0) }.first
    }

    /// 按类名找视图,给私有的组件用
    @MainActor
    private static func firstView(named name: String, in view: NSView) -> NSView? {
        if String(describing: type(of: view)) == name { return view }
        return view.subviews.lazy.compactMap { firstView(named: name, in: $0) }.first
    }
}

/// 无边框窗口默认当不了主窗口,回复气泡的输入框要它能接键盘
private final class GalleryKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
