import AppKit
import SwiftUI

extension TranscriptTurn {
    /// 顺序与消息行一致，生成图在普通附件之前。
    var previewURLs: [URL] {
        [userMessage, assistantMessage].compactMap { $0 }.flatMap { message -> [URL] in
            let media = GeneratedImageMedia.partition(for: message)
            let generated = media.tiles.compactMap { tile -> URL? in
                guard case let .completed(path) = tile.phase else { return nil }
                return URL(fileURLWithPath: path)
            }
            return generated + media.attachments.filter(Attachment.isImage)
        }
    }
}

@MainActor
@Observable
final class DesktopImagePreview {
    let items: [(url: URL, image: NSImage)]
    private(set) var index: Int
    static let zoomRange: ClosedRange<CGFloat> = 0.05...4
    private(set) var zoom: CGFloat = 1
    @ObservationIgnored private var offset = CGSize.zero

    init(urls: [URL], selected: URL, image: NSImage) {
        var seen = Set<URL>()
        var images: [(url: URL, image: NSImage)] = []
        var selectedIndex = 0
        for url in urls + [selected] where seen.insert(url).inserted {
            if url == selected {
                selectedIndex = images.count
                images.append((url, image))
            } else if let loaded = ImageCache.image(at: url) {
                images.append((url, loaded))
            }
        }
        items = images
        index = selectedIndex
    }

    /// 共享缩略图仅在桌面主窗口接管点击，按当前绑定的消息行或草稿确定范围。
    static func present(from view: NSView, url: URL, image: NSImage) -> Bool {
        guard let root = view.window?.contentView as? DesktopWindowContentView else { return false }
        var urls: [URL] = []
        var parent = view.superview
        while let current = parent {
            if let row = current as? TranscriptMessageRowNSView {
                urls = row.turn?.previewURLs ?? []
                break
            }
            if let draft = current as? ComposerAttachmentStripNSView {
                urls = draft.previewURLs
                break
            }
            parent = current.superview
        }
        root.navigation.imagePreview = DesktopImagePreview(urls: urls, selected: url, image: image)
        return true
    }

    func select(_ position: Int) {
        guard items.indices.contains(position), position != index else { return }
        index = position
        resetZoom()
    }

    func resetZoom() {
        zoom = 1
        offset = .zero
    }

    func setZoom(_ value: CGFloat, anchor: CGPoint = .zero) {
        let next = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, value))
        // anchor 相对视口中心，保持指针下的原图像素位置不变。
        let ratio = next / zoom
        offset = CGSize(width: anchor.x + (offset.width - anchor.x) * ratio,
                        height: anchor.y + (offset.height - anchor.y) * ratio)
        zoom = next
    }

    func pan(by delta: CGSize) {
        offset.width += delta.width
        offset.height += delta.height
    }

    // 按当前屏幕倍率计算绘制范围，同时把拖动位置约束到可见边界。
    func imageFrame(in bounds: CGRect, displayScale: CGFloat) -> CGRect {
        let image = items[index].image
        // 位图像素与屏幕物理像素一一对应，避免文件 DPI 改变 100% 的显示尺寸。
        let rep = image.representations.max { $0.pixelsWide < $1.pixelsWide }
        let width = CGFloat(rep?.pixelsWide ?? 0)
        let height = CGFloat(rep?.pixelsHigh ?? 0)
        let pixels = width > 0 && height > 0 ? CGSize(width: width, height: height) : image.size
        let size = CGSize(width: pixels.width * zoom / displayScale, height: pixels.height * zoom / displayScale)
        let dx = max(0, (size.width - bounds.width) / 2)
        let dy = max(0, (size.height - bounds.height) / 2)
        // 抵达边缘后丢弃多余位移，反向拖动时立即响应。
        offset = CGSize(width: min(dx, max(-dx, offset.width)), height: min(dy, max(-dy, offset.height)))
        let x = bounds.midX + offset.width - size.width / 2
        let y = bounds.midY + offset.height - size.height / 2
        return CGRect(x: (x * displayScale).rounded() / displayScale,
                      y: (y * displayScale).rounded() / displayScale, width: size.width, height: size.height)
    }
}

extension DesktopNavigation {
    /// 只消费预览面板的裸方向键和 Esc，确认框优先接收按键。
    func handleImagePreviewKey(_ event: NSEvent) -> Bool {
        guard let imagePreview, confirm == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        switch event.keyCode {
        case 123: imagePreview.select(imagePreview.index - 1)
        case 124: imagePreview.select(imagePreview.index + 1)
        case 53: self.imagePreview = nil
        default: return false
        }
        return true
    }
}

struct DesktopImageOverlay: View {
    @ObservedObject var navigation: DesktopNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let preview = navigation.imagePreview {
                PreviewBackdrop()
                    .opacity(0.55)
                    .allowsHitTesting(false)
                Color.black.opacity(0.50)
                    .onTapGesture { navigation.imagePreview = nil }
                ImageGallery(preview: preview) { navigation.imagePreview = nil }
                    .id(ObjectIdentifier(preview))
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityLabel("图片预览")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: navigation.imagePreview != nil)
    }
}

// 预览位于独立的透明面板，模糊只采样面板后面的主窗口。
private struct PreviewBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .hudWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct ImageCanvas: NSViewRepresentable {
    let preview: DesktopImagePreview
    let close: () -> Void

    func makeNSView(context: Context) -> ImageCanvasView {
        ImageCanvasView(preview: preview, close: close)
    }

    func updateNSView(_ view: ImageCanvasView, context: Context) {
        view.setAccessibilityLabel(preview.items[preview.index].url.lastPathComponent)
        view.setAccessibilityValue("\(Int((preview.zoom * 100).rounded()))%")
        view.needsDisplay = true
    }
}

final class ImageCanvasView: FlippedNSView {
    private let preview: DesktopImagePreview
    private let close: () -> Void
    private var press: CGPoint?
    private var dragged = false

    init(preview: DesktopImagePreview, close: @escaping () -> Void) {
        self.preview = preview
        self.close = close
        super.init(frame: .zero)
        clipsToBounds = true
        layerContentsRedrawPolicy = .duringViewResize
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var imageFrame: CGRect {
        preview.imageFrame(in: bounds, displayScale: window?.backingScaleFactor ?? 1)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let frame = imageFrame
        NSBezierPath(roundedRect: frame, xRadius: 5, yRadius: 5).addClip()
        preview.items[preview.index].image.draw(in: frame, from: .zero, operation: .sourceOver,
                                                fraction: 1, respectFlipped: true, hints: nil)
    }

    private func zoom(by factor: CGFloat, at point: CGPoint) {
        let anchor = imageFrame.contains(point) ? CGPoint(x: point.x - bounds.midX, y: point.y - bounds.midY) : .zero
        preview.setZoom(preview.zoom * factor, anchor: anchor)
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        press = convert(event.locationInWindow, from: nil)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, dragged || imageFrame.contains(press) else { return }
        let point = convert(event.locationInWindow, from: nil)
        let delta = CGSize(width: point.x - press.x, height: point.y - press.y)
        guard dragged || hypot(delta.width, delta.height) > 4 else { return }
        dragged = true
        self.press = point
        preview.pan(by: delta)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil }
        guard let press, !dragged else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - press.x, point.y - press.y) <= 4 else { return }
        if !imageFrame.contains(point) {
            close()
        } else if preview.zoom == 1 {
            zoom(by: 2, at: point)
        } else {
            preview.resetZoom()
            needsDisplay = true
        }
    }
}

private struct ImageGallery: View {
    let preview: DesktopImagePreview
    let close: () -> Void
    private var zoom: CGFloat { preview.zoom }
    private var multiple: Bool { preview.items.count > 1 }
    private var index: Int { preview.index }

    var body: some View {
        VStack(spacing: 0) {
            header
            ImageCanvas(preview: preview, close: close)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if multiple {
                        HStack {
                            arrow(-1)
                            Spacer()
                            arrow(1)
                        }
                        .padding(.horizontal, 14)
                    }
                }
            if multiple { filmstrip } else { Color.clear.frame(height: 20) }
        }
        .foregroundStyle(DeskInk.primary)
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text(preview.items[index].url.lastPathComponent)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 320, alignment: .leading)
            Spacer()
            Button { preview.setZoom(zoom / 1.25) } label: {
                Image(systemName: "minus").frame(width: 36, height: 36).contentShape(Rectangle())
            }.disabled(zoom <= DesktopImagePreview.zoomRange.lowerBound).help("缩小")
            Button { preview.resetZoom() } label: {
                Text("\(Int((zoom * 100).rounded()))%")
                    .frame(width: 62, height: 36).contentShape(Rectangle())
            }.help("恢复原图大小")
            Button { preview.setZoom(zoom * 1.25) } label: {
                Image(systemName: "plus").frame(width: 36, height: 36).contentShape(Rectangle())
            }.disabled(zoom >= DesktopImagePreview.zoomRange.upperBound).help("放大")
            Button(action: close) {
                Image(systemName: "xmark").frame(width: 36, height: 36)
                    .background(DeskInk.selection, in: Circle())
            }.padding(.leading, 12).help("关闭 (Esc)")
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
        .overlay {
            if multiple {
                Text("本轮　\(index + 1) / \(preview.items.count)").foregroundStyle(DeskInk.secondary)
            }
        }
        .monospacedDigit()
        .background(Color.black.opacity(0.65).allowsHitTesting(false))
    }

    private func arrow(_ delta: Int) -> some View {
        Button { preview.select(index + delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.65), in: Circle())
                .overlay(Circle().strokeBorder(DeskInk.selection))
        }
        .disabled(!preview.items.indices.contains(index + delta))
        .help(delta < 0 ? "上一张 (←)" : "下一张 (→)")
    }

    private var filmstrip: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(preview.items.indices, id: \.self) { i in
                        Button { preview.select(i) } label: {
                            Image(nsImage: preview.items[i].image).resizable().scaledToFill()
                                .frame(width: 64, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                                .opacity(index == i ? 1 : 0.58)
                                .overlay {
                                    if index == i {
                                        RoundedRectangle(cornerRadius: 9).stroke(WaiInk.running, lineWidth: 2).padding(-3)
                                    }
                                }
                        }
                        .accessibilityLabel(preview.items[i].url.lastPathComponent)
                    }
                }
                .padding(8)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center)
            .onChange(of: index, initial: true) { reader.scrollTo(index, anchor: .center) }
        }
        .frame(height: 74)
    }
}
