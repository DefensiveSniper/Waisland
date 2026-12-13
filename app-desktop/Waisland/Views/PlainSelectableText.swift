import SwiftUI
import AppKit

/// 用户气泡的可选纯文本:与助手回复同一套 `SelectableMarkdownTextView`(NSTextView),
/// 取代 SwiftUI `Text.textSelection`。
///
/// 为什么不用 `.textSelection`:macOS 上 SwiftUI 的选择层点别处不会取消选区,
/// 与相邻回复(NSTextView)的选区互不知会 —— 会话里同时挂着两处高亮、怎么点都清不掉;
/// 它的 SelectionOverlay 还出过整岛 100% CPU 的重布局死循环。
/// 宽度按内容收拢(气泡贴右 hug 内容),上限为提议宽。
struct PlainSelectableText: NSViewRepresentable {
    let text: String
    var fontSize: CGFloat = 13
    var opacity: CGFloat = 0.9
    /// 等宽字(报错原文这类)
    var monospaced = false
    /// 文字上下各留的空(算在视图里):选中高亮比字高出半个行距,不留就会被视图边缘裁掉
    var verticalInset: CGFloat = 0

    final class Coordinator {
        var key: String?
        /// 这段文字在各提议宽下量过的尺寸。滚动时 SwiftUI 每帧都来问,
        /// 不记的话每问一次都要把容器宽改两遍、整段重排。文字或样式变了就清掉。
        var measured: [CGFloat: CGSize] = [:]
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> SelectableMarkdownTextView {
        let tv = Self.makeTextView()
        apply(to: tv, context: context)
        return tv
    }

    func updateNSView(_ tv: SelectableMarkdownTextView, context: Context) {
        tv.quoteReplyTarget = context.environment.quoteReplyTarget
        apply(to: tv, context: context)
    }

    /// 主窗口里点小标签交给右侧面板
    private static func route(_ tv: SelectableMarkdownTextView, _ environment: EnvironmentValues) {
        let router = environment.transcriptLinkRouter
        if tv.linkRouter != router { tv.linkRouter = router }
    }

    private func apply(to tv: SelectableMarkdownTextView, context: Context) {
        Self.apply(text: text, fontSize: fontSize, opacity: opacity, monospaced: monospaced,
                   verticalInset: verticalInset, to: tv, environment: context.environment,
                   coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      nsView tv: SelectableMarkdownTextView,
                      context: Context) -> CGSize? {
        let limit: CGFloat = {
            guard let w = proposal.width, w.isFinite, w > 1 else { return .greatestFiniteMagnitude }
            return w
        }()
        if let known = context.coordinator.measured[limit] {
            if tv.frame.size != known { tv.frame.size = known }
            return known
        }
        guard let text = Self.fit(tv, limit: limit, hug: true) else { return nil }
        let size = CGSize(width: text.width, height: text.height + verticalInset * 2)
        if tv.frame.size != size { tv.frame.size = size }
        if context.coordinator.measured.count >= 8 { context.coordinator.measured.removeAll() }
        context.coordinator.measured[limit] = size
        return size
    }

    // MARK: - 与 ScrollingSelectableText 共用

    static func makeTextView() -> SelectableMarkdownTextView {
        let tv = SelectableMarkdownTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        // 容器宽由 sizeThatFits 自己管:跟随视图宽会在 SwiftUI 试探不同提议宽时来回抖。
        tv.textContainer?.widthTracksTextView = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isAutomaticLinkDetectionEnabled = false
        tv.displaysLinkToolTips = false
        tv.linkTextAttributes = [:]
        return tv
    }

    /// 只在文本/样式真变化时重设 storage —— 否则父级任何一次重算都会清掉用户的选区。
    static func apply(text: String, fontSize: CGFloat, opacity: CGFloat, monospaced: Bool,
                      verticalInset: CGFloat, to tv: SelectableMarkdownTextView,
                      environment: EnvironmentValues, coordinator: Coordinator) {
        let inset = NSSize(width: 0, height: verticalInset)
        if tv.textContainerInset != inset { tv.textContainerInset = inset }
        route(tv, environment)
        // 默认字号时跟所在界面的正文排版走,主窗口里用户气泡与回复同字号同行距
        let typography = environment.markdownTypography
        let size = fontSize == MarkdownTypography.island.bodySize ? typography.bodySize : fontSize
        let slugs = environment.transcriptLinkRouter != nil && !monospaced
        let key = "\(size)|\(typography.lineSpacing)|\(opacity)|\(monospaced)|\(slugs)|\(text)"
        guard coordinator.key != key else { return }
        coordinator.key = key
        coordinator.measured.removeAll()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = typography.lineSpacing
        let attrs: [NSAttributedString.Key: Any] = [
            .font: monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size),
            .foregroundColor: NSColor.white.withAlphaComponent(opacity),
            .paragraphStyle: para,
        ]
        tv.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        if slugs, let storage = tv.textStorage {
            TextSlugs.decorate(storage)
            tv.layoutManager?.invalidateGlyphs(forCharacterRange: NSRange(location: 0, length: storage.length),
                                               changeInLength: 0, actualCharacterRange: nil)
        }
        tv.refreshRichTextTooltips()
    }

    /// 按 `limit` 宽排版,返回文字占的宽高(不含上下留白)。`hug` = 宽度收拢到文字实际用掉的宽。
    static func fit(_ tv: SelectableMarkdownTextView, limit: CGFloat, hug: Bool) -> CGSize? {
        guard let tc = tv.textContainer, let lm = tv.layoutManager else { return nil }
        // 自然宽用同一套排版量:先把容器放到上限宽排一次,取实际用掉的宽。
        // 不能用 attributedString().boundingRect —— 那是另一套排版,中文标点等字宽比这里
        // 略窄,按它定的宽再排,末尾一个字会被挤到第二行(短句气泡莫名在最后一个字前折行)。
        if tc.containerSize.width != limit {
            tc.containerSize = NSSize(width: limit, height: .greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)
        var width = limit
        if hug || !limit.isFinite || limit >= .greatestFiniteMagnitude {
            width = max(1, min(limit, ceil(lm.usedRect(for: tc).width)))
            if tc.containerSize.width != width {
                tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            }
            lm.ensureLayout(for: tc)
        }
        return CGSize(width: width, height: ceil(lm.usedRect(for: tc).height))
    }

    /// 纯 AppKit 调用入口:不经过 SwiftUI Environment 直接应用纯文本与路径小标签。
    @MainActor
    static func applyDirect(text: String, fontSize: CGFloat, opacity: CGFloat, monospaced: Bool,
                            verticalInset: CGFloat, typography: MarkdownTypography,
                            linkRouter: TranscriptLinkRouter?, quoteReplyTarget: SurfaceState?,
                            to tv: SelectableMarkdownTextView, coordinator: Coordinator) {
        let inset = NSSize(width: 0, height: verticalInset)
        if tv.textContainerInset != inset { tv.textContainerInset = inset }
        if tv.linkRouter != linkRouter { tv.linkRouter = linkRouter }
        tv.quoteReplyTarget = quoteReplyTarget
        let size = fontSize == MarkdownTypography.island.bodySize ? typography.bodySize : fontSize
        let slugs = linkRouter != nil && !monospaced
        let key = "\(size)|\(typography.lineSpacing)|\(opacity)|\(monospaced)|\(slugs)|\(text)"
        guard coordinator.key != key else { return }
        coordinator.key = key
        coordinator.measured.removeAll()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = typography.lineSpacing
        let attrs: [NSAttributedString.Key: Any] = [
            .font: monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size),
            .foregroundColor: NSColor.white.withAlphaComponent(opacity),
            .paragraphStyle: para,
        ]
        tv.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        if slugs, let storage = tv.textStorage {
            TextSlugs.decorate(storage)
            tv.layoutManager?.invalidateGlyphs(forCharacterRange: NSRange(location: 0, length: storage.length),
                                               changeInLength: 0, actualCharacterRange: nil)
        }
        tv.refreshRichTextTooltips()
    }
}

/// 纯 AppKit 可选纯文本控制器:用户气泡与长消息展开正文共用。
@MainActor
final class PlainTextController {
    let textView = PlainSelectableText.makeTextView()
    private let coordinator = PlainSelectableText.Coordinator()
    private var verticalInset: CGFloat = 0

    func configure(text: String, fontSize: CGFloat = 13, opacity: CGFloat = 0.9,
                   monospaced: Bool = false, verticalInset: CGFloat = 0,
                   typography: MarkdownTypography, linkRouter: TranscriptLinkRouter?,
                   quoteReplyTarget: SurfaceState?) {
        self.verticalInset = verticalInset
        PlainSelectableText.applyDirect(
            text: text, fontSize: fontSize, opacity: opacity, monospaced: monospaced,
            verticalInset: verticalInset, typography: typography,
            linkRouter: linkRouter, quoteReplyTarget: quoteReplyTarget,
            to: textView, coordinator: coordinator
        )
    }

    func measure(limit: CGFloat, hug: Bool) -> CGSize {
        let clamped = max(1, limit)
        let cacheKey = hug ? clamped : -clamped
        if let known = coordinator.measured[cacheKey] {
            if textView.frame.size != known { textView.frame.size = known }
            return known
        }
        guard let fitted = PlainSelectableText.fit(textView, limit: clamped, hug: hug) else {
            return .zero
        }
        let size = CGSize(width: fitted.width, height: fitted.height + verticalInset * 2)
        if textView.frame.size != size { textView.frame.size = size }
        if coordinator.measured.count >= 8 { coordinator.measured.removeAll() }
        coordinator.measured[cacheKey] = size
        return size
    }
}

/// 用户气泡里「@」引用的网页标签与盘上确有的绝对路径,画成和回复里一样的小标签:
/// 只露网页标题或文件名并前置类型图标,其余的字还在,复制出来仍是原文。
enum TextSlugs {
    private struct Item {
        let range: NSRange
        let visible: NSRange
        let url: URL?
        let symbol: String
        let tooltip: String?
    }

    static func decorate(_ storage: NSTextStorage) {
        let raw = storage.string
        guard !raw.isEmpty else { return }
        var items: [Item] = []
        var taken: [NSRange] = []
        for match in TabReference.matches(in: raw) {
            switch match.target {
            case .web(let url):
                items.append(Item(range: match.range, visible: match.titleRange, url: url,
                                  symbol: "globe", tooltip: url.absoluteString))
            case .terminal:
                items.append(Item(range: match.range, visible: match.titleRange, url: nil,
                                  symbol: "apple.terminal", tooltip: nil))
            case .space(let id):
                let url = URL(string: "\(SpaceFiles.scheme)://\(id)")
                items.append(Item(range: match.range, visible: match.titleRange, url: url,
                                  symbol: SpaceLibrary.defaultIcon, tooltip: "空间：\(id)"))
            case .window:
                items.append(Item(range: match.range, visible: match.titleRange, url: nil,
                                  symbol: "macwindow", tooltip: nil))
            }
            taken.append(match.range)
        }
        for match in PathSlugScanner.matches(in: raw, excluding: taken) {
            let localVisible = SelectableMarkdownTextView.visibleSlugRange(in: match.text)
            let visible = NSRange(location: match.range.location + localVisible.location,
                                  length: localVisible.length)
            items.append(Item(range: match.range, visible: visible, url: match.url,
                              symbol: PathSlugIcon.symbol(for: match.url), tooltip: match.url.path))
        }
        guard !items.isEmpty else { return }

        let baseFont = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            ?? NSFont.systemFont(ofSize: 13)
        let slugFont = NSFont.monospacedSystemFont(ofSize: max(11, baseFont.pointSize - 0.5), weight: .regular)

        storage.beginEditing()
        defer { storage.endEditing() }
        for item in items.sorted(by: { $0.range.location > $1.range.location }) {
            guard item.visible.length > 0 else { continue }
            let slotLoc = item.range.location
            let para = storage.attribute(.paragraphStyle, at: slotLoc, effectiveRange: nil)
            let slugKey = item.url ?? URL(string: "wai-window:")!

            var slotAttrs: [NSAttributedString.Key: Any] = [
                .attachment: PathSlugIconAttachment(symbol: item.symbol, font: slugFont),
                .mdSlugIconSlot: true,
                .mdCopyExcluded: true,
                .font: slugFont,
                .mdPathSlug: slugKey,
            ]
            if let url = item.url { slotAttrs[.link] = url }
            if let tooltip = item.tooltip { slotAttrs[.waiTooltip] = tooltip }
            if let para { slotAttrs[.paragraphStyle] = para }
            storage.insert(NSAttributedString(string: "\u{FFFC}", attributes: slotAttrs), at: slotLoc)

            let shiftedRange = NSRange(location: item.range.location + 1, length: item.range.length)
            let shiftedVisible = NSRange(location: item.visible.location + 1, length: item.visible.length)
            var textAttrs: [NSAttributedString.Key: Any] = [
                .mdPathSlug: slugKey,
                .foregroundColor: PathSlugStyle.text,
                .font: slugFont,
            ]
            if let url = item.url { textAttrs[.link] = url }
            if let tooltip = item.tooltip { textAttrs[.waiTooltip] = tooltip }
            storage.addAttributes(textAttrs, range: shiftedRange)

            let before = NSRange(location: shiftedRange.location, length: shiftedVisible.location - shiftedRange.location)
            let after = NSRange(location: NSMaxRange(shiftedVisible), length: NSMaxRange(shiftedRange) - NSMaxRange(shiftedVisible))
            for hidden in [before, after] where hidden.length > 0 {
                storage.addAttribute(.mdSlugHidden, value: true, range: hidden)
            }

            let ns = storage.string as NSString
            storage.addAttribute(.kern, value: PathSlugStyle.rightPad + PathSlugStyle.outerGap,
                                 range: ns.rangeOfComposedCharacterSequence(at: NSMaxRange(shiftedVisible) - 1))
            if slotLoc > 0 {
                let prevRange = ns.rangeOfComposedCharacterSequence(at: slotLoc - 1)
                let prevChar = ns.character(at: prevRange.location)
                if prevChar != 0x0A && prevChar != 0x2028
                    && storage.attribute(.mdPathSlug, at: prevRange.location, effectiveRange: nil) == nil {
                    storage.addAttribute(.kern, value: PathSlugStyle.outerGap, range: prevRange)
                }
            }
        }
    }
}

/// 前 `maxLines` 行截断高度计算工具（报错卡原文用）。
enum ScrollingSelectableText {
    /// 前 `maxLines` 行的高度(第 maxLines 行底下的行距不算);不到这么多行时为 nil。
    static func cappedHeight(_ tv: SelectableMarkdownTextView, maxLines: Int) -> CGFloat? {
        guard let lm = tv.layoutManager, maxLines > 0 else { return nil }
        var count = 0
        var cap: CGFloat?
        lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) {
            _, used, _, glyphs, stop in
            count += 1
            guard count == maxLines else { return }
            stop.pointee = true
            // 第 maxLines 行后面还有字,它的已用区带着行距:扣掉,只量到字的底边
            guard NSMaxRange(glyphs) < lm.numberOfGlyphs, let storage = tv.textStorage else { return }
            let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let spacing = (storage.attribute(.paragraphStyle, at: chars.location, effectiveRange: nil)
                as? NSParagraphStyle)?.lineSpacing ?? 0
            cap = ceil(used.maxY - spacing)
        }
        return cap
    }
}

/// 报错原文的滚动框:文字视图跟着框宽重排;内容没超出时滚轮交给外面的会话记录,不在这里卡住。
final class CappedTextScrollView: NSScrollView {
    weak var textView: SelectableMarkdownTextView?
    var verticalInset: CGFloat = 0
    /// sizeThatFits 正在按试探宽量高:这时不跟着框宽重排
    var isMeasuring = false

    override func tile() {
        super.tile()
        fitDocument()
    }

    override func layout() {
        super.layout()
        fitDocument()
    }

    func fitDocument() {
        guard !isMeasuring, let tv = textView else { return }
        let width = contentView.bounds.width
        guard width > 1, let text = PlainSelectableText.fit(tv, limit: width, hug: false) else { return }
        let size = NSSize(width: width, height: text.height + verticalInset * 2)
        if tv.frame.size != size { tv.frame.size = size }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let doc = documentView, doc.frame.height > contentView.bounds.height + 0.5 else {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
