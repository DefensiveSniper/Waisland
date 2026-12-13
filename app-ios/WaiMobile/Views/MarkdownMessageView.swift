import SwiftUI
import UIKit
import WaiMobileCore

/// 复用 WaiMobileCore 共享 Markdown 与公式管线的气泡正文渲染器（与 Mac 端语义一致）。
struct MarkdownMessageView: View {
    let blocks: [MarkdownBlock]
    let references: [CitationNormalizer.Reference]
    let isUserBubble: Bool

    init(text: String, isUserBubble: Bool, isStreaming: Bool = false) {
        let normalized = CitationNormalizer.normalize(text)
        self.blocks = MarkdownParser.cachedParse(normalized.text, cacheResult: !isStreaming)
        self.references = normalized.references
        self.isUserBubble = isUserBubble
    }

    init(segment: MarkdownBubbleSegment, isUserBubble: Bool) {
        self.blocks = segment.blocks
        self.references = segment.references
        self.isUserBubble = isUserBubble
    }

    private static let codeWindowBg = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x16 / 255)
    private static let codeWindowBorder = Color(red: 0x2E / 255, green: 0x2E / 255, blue: 0x32 / 255)
    private static let tableHeadText = Color(red: 0x98 / 255, green: 0x98 / 255, blue: 0x9D / 255)

    private var baseTextColor: UIColor {
        isUserBubble ? .white : UIColor(white: 1.0, alpha: 0.93)
    }

    private var linkColor: UIColor {
        isUserBubble
            ? UIColor(white: 1.0, alpha: 0.96)
            : UIColor(red: 0x41 / 255, green: 0x8F / 255, blue: 0xDE / 255, alpha: 1.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                renderBlock(block)
            }

            if !references.isEmpty {
                citationFooter(references)
            }
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            let size = headingFontSize(level)
            inlineText(
                content,
                font: .systemFont(ofSize: size, weight: .semibold),
                color: baseTextColor
            )
            .padding(.top, level <= 2 ? 4 : 2)

        case .paragraph(let content):
            inlineText(
                content,
                font: .systemFont(ofSize: 15, weight: .regular),
                color: baseTextColor
            )
            .lineSpacing(3)

        case .list(let items):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if item.marker == "•" {
                            bulletDot
                        } else {
                            Text(item.marker)
                                .font(item.ordered ? .system(size: 13.5, design: .monospaced) : .system(size: 14, weight: .semibold))
                                .foregroundStyle(listMarkerColor(item.marker))
                                .frame(minWidth: item.ordered ? 20 : 12, alignment: .trailing)
                        }

                        inlineText(
                            item.text,
                            font: .systemFont(ofSize: 15, weight: .regular),
                            color: baseTextColor
                        )
                        .lineSpacing(2.5)
                    }
                    .padding(.leading, CGFloat(min(item.indent, 4)) * 14)
                }
            }

        case .code(let language, let code):
            MarkdownCodeWindowView(language: language, code: code)

        case .quote(let lines):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isUserBubble ? Color.white.opacity(0.45) : WaiMobileInk.mute.opacity(0.6))
                    .frame(width: 3)

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        inlineText(
                            line,
                            font: .systemFont(ofSize: 14.5, weight: .regular),
                            color: isUserBubble ? UIColor(white: 1.0, alpha: 0.86) : UIColor(white: 1.0, alpha: 0.74)
                        )
                        .lineSpacing(2)
                    }
                }
            }
            .padding(.vertical, 2)

        case .table(let header, let rows, let aligns):
            tableBlockView(header: header, rows: rows, aligns: aligns)

        case .rule:
            Rectangle()
                .fill(isUserBubble ? Color.white.opacity(0.28) : WaiMobileInk.hairline)
                .frame(height: 1)
                .padding(.vertical, 2)
        }
    }

    private func inlineText(_ raw: String, font: UIFont, color: UIColor) -> Text {
        let attributed = Self.buildInlineAttributed(
            raw,
            font: font,
            color: color,
            linkColor: linkColor
        )
        return Text(attributed)
    }

    private func tableBlockView(header: [String], rows: [[String]], aligns: [MarkdownTableAlign]) -> some View {
        let colCount = max(header.count, rows.map(\.count).max() ?? 0)
        let resolvedAligns = (0..<colCount).map { idx -> HorizontalAlignment in
            let explicit = idx < aligns.count ? aligns[idx] : .auto
            switch explicit {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            case .auto: return Self.isNumericColumn(idx, in: rows) ? .trailing : .leading
            }
        }

        return ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<colCount, id: \.self) { col in
                        let cell = col < header.count ? header[col] : ""
                        inlineText(
                            cell,
                            font: .systemFont(ofSize: 12.5, weight: .semibold),
                            color: UIColor(Self.tableHeadText)
                        )
                        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAligns[col], vertical: .center))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                }

                Rectangle()
                    .fill(WaiMobileInk.mute.opacity(0.45))
                    .frame(height: 1)
                    .gridCellUnsizedAxes(.horizontal)

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    if rowIdx > 0 {
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let cell = col < row.count ? row[col] : ""
                            let numeric = Self.isNumericColumn(col, in: rows)
                            inlineText(
                                cell,
                                font: numeric
                                    ? .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
                                    : .systemFont(ofSize: 13, weight: .regular),
                                color: UIColor(white: 1.0, alpha: 0.88)
                            )
                            .frame(maxWidth: .infinity, alignment: Alignment(horizontal: resolvedAligns[col], vertical: .center))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                    }
                }
            }
            .padding(.bottom, 4)
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.codeWindowBg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Self.codeWindowBorder, lineWidth: 1))
    }

    private func citationFooter(_ refs: [CitationNormalizer.Reference]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(refs, id: \.number) { ref in
                    if let url = URL(string: ref.url) {
                        Link(destination: url) {
                            HStack(spacing: 4) {
                                Text("\(ref.number)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isUserBubble ? WaiMobileInk.running : WaiMobileInk.onAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(isUserBubble ? Color.white : WaiMobileInk.running))
                                Text(ref.label)
                                    .font(.caption2)
                                    .foregroundStyle(isUserBubble ? Color.white.opacity(0.9) : WaiMobileInk.secondaryText)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(isUserBubble ? Color.black.opacity(0.18) : WaiMobileInk.surface))
                        }
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func headingFontSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 18
        case 2: return 16.5
        case 3: return 15.5
        default: return 15
        }
    }

    // 实心圆代替字形「•」，按首行基线对齐到大写字母高度中线（与中文字面中心一致）
    private var bulletDot: some View {
        let body = UIFont.systemFont(ofSize: 15)
        let d = ceil(body.pointSize * MarkdownListItem.bulletScale)
        return Circle()
            .fill(listMarkerColor("•"))
            .frame(width: d, height: d)
            .alignmentGuide(.firstTextBaseline) { dim in dim[VerticalAlignment.center] + body.capHeight / 2 }
            .frame(width: 12, alignment: .trailing)
    }

    private func listMarkerColor(_ marker: String) -> Color {
        if marker == "☑" { return isUserBubble ? .white : WaiMobileInk.done }
        if marker == "☐" { return isUserBubble ? Color.white.opacity(0.8) : WaiMobileInk.mute }
        return isUserBubble ? Color.white.opacity(0.85) : WaiMobileInk.secondaryText
    }

    private static func isNumericColumn(_ col: Int, in rows: [[String]]) -> Bool {
        var nonEmpty = 0
        for row in rows where col < row.count {
            let trimmed = row[col].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "-", trimmed != "—" else { continue }
            nonEmpty += 1
            let cleaned = trimmed
                .replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: "%", with: "")
                .replacingOccurrences(of: "$", with: "")
                .replacingOccurrences(of: "¥", with: "")
                .replacingOccurrences(of: "ms", with: "")
                .replacingOccurrences(of: "s", with: "")
            if Double(cleaned) == nil { return false }
        }
        return nonEmpty > 0
    }

    /// 复用 WaiMobileCore 的 MathInline + MarkdownInline，落成带字形、上下标与链接的 AttributedString。
    private static func buildInlineAttributed(
        _ raw: String,
        font: UIFont,
        color: UIColor,
        linkColor: UIColor
    ) -> AttributedString {
        let (masked, mathSpans) = MathInline.mask(raw)
        let parsed = MarkdownInline.attributed(masked)
        let out = NSMutableAttributedString()

        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            guard !piece.isEmpty else { continue }

            var resolvedFont = font
            let intent = run.inlinePresentationIntent
            if let intent {
                if intent.contains(.code) {
                    resolvedFont = UIFont.monospacedSystemFont(ofSize: max(12, font.pointSize - 1), weight: .regular)
                } else {
                    var traits = font.fontDescriptor.symbolicTraits
                    if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                    if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                    if let desc = font.fontDescriptor.withSymbolicTraits(traits) {
                        resolvedFont = UIFont(descriptor: desc, size: font.pointSize)
                    }
                }
            }

            if let link = run.link, CitationNormalizer.isBadgeLabel(piece) {
                let badgeAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: max(10, font.pointSize - 3.5), weight: .semibold),
                    .foregroundColor: linkColor,
                    .baselineOffset: 2.5,
                    .link: link,
                ]
                out.append(NSAttributedString(string: " \(piece)", attributes: badgeAttrs))
                continue
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: resolvedFont,
                .foregroundColor: color,
            ]
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = linkColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let intent, intent.contains(.strikethrough) {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }

        MathInline.substitute(out, spans: mathSpans, font: font, color: color)
        MathInline.restoreLineBreaks(out)

        if out.length == 0 {
            return AttributedString(raw)
        }
        return (try? AttributedString(out, including: \.uiKit)) ?? AttributedString(out.string)
    }
}

private struct MarkdownCodeWindowView: View {
    let language: String?
    let code: String

    @State private var copied = false

    private static let bg = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x16 / 255)
    private static let border = Color(red: 0x2E / 255, green: 0x2E / 255, blue: 0x32 / 255)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                WaiPixelMascot(tint: WaiMobileInk.standby, size: 13)
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WaiMobileInk.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = code
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        copied = false
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copied ? WaiMobileInk.done : WaiMobileInk.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.bg))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Self.border, lineWidth: 1))
    }
}
