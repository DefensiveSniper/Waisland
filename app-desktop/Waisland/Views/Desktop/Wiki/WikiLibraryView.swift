import SwiftUI

/// 主窗口的知识库页:左边搜索、分类、排序和页面列表,右边直接读选中的那页。只读。
struct WikiLibraryView: View {
    @ObservedObject var model: WikiLibraryModel
    let navigation: DesktopNavigation

    static let listWidth: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HomeHeader(title: "知识库", detail: model.loaded ? "\(model.pages.count) 页" : "",
                       summary: summary, panel: navigation.rightPanel)
            HStack(spacing: 0) {
                WikiPageListColumn(model: model, navigation: navigation)
                    .frame(width: Self.listWidth)
                Rectangle().fill(DeskInk.hairline).frame(width: 1)
                WikiPageReader(model: model, panel: navigation.rightPanel)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            .sidebarFill()
        }
        .onAppear { model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .wikiEventsDidArrive)) { _ in model.refresh() }
    }

    private var summary: String {
        guard let latest = model.latestUpdated else { return "" }
        return "最近一次更新是\(WikiLibrary.dateText(latest))"
    }
}

// MARK: - 左栏

private struct WikiPageListColumn: View {
    @ObservedObject var model: WikiLibraryModel
    let navigation: DesktopNavigation
    @ObservedObject private var themeStore = ThemeStore.shared

    private static let kinds: [(value: WikiPageInfo.Kind?, label: String)] =
        [(nil, "全部")] + WikiPageInfo.Kind.allCases.map { (Optional($0), $0.label) }

    var body: some View {
        let now = Date()
        VStack(spacing: 0) {
            WikiSearchField(text: $model.query)
                .padding(.horizontal, 12)
                .padding(.top, 12)
            SlidingSegments(items: Self.kinds, selection: $model.kind, segmentPadding: 6, fillsWidth: true)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            HStack(spacing: 8) {
                Text(countText)
                    .font(.system(size: 12))
                    .foregroundStyle(DeskInk.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                WikiOrderButton(model: model, navigation: navigation)
            }
            .padding(.leading, 20)
            .padding(.trailing, 12)
            .frame(height: 34)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 1) {
                        ForEach(model.visible) { page in
                            WikiPageRow(page: page, selected: page.id == model.selectedID,
                                        showsKind: model.kind == nil, now: now) {
                                model.select(page.id)
                            }
                            .id(page.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.never)
                .overlay {
                    if model.loaded, model.visible.isEmpty {
                        let theme = themeStore.active
                        VStack(spacing: 8) {
                            if !theme.isDefault {
                                Image(systemName: "books.vertical")
                                    .font(.system(size: 22, weight: .light))
                                    .foregroundStyle(theme.tokens.accent.withAlpha(0.75).swiftUIColor)
                            }
                            Text(model.pages.isEmpty ? "知识库里还没有内容" : "没有找到这样的页面")
                                .font(.system(size: 12.5))
                                .foregroundStyle(DeskInk.secondary)
                        }
                    }
                }
                .onChange(of: model.revealToken) { _, _ in
                    guard let id = model.selectedID else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private var countText: String {
        if !model.query.trimmingCharacters(in: .whitespaces).isEmpty {
            return "找到 \(model.visible.count) 页"
        }
        return "\(model.kind?.label ?? "全部") \(model.count(of: model.kind)) 页"
    }
}

private struct WikiSearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12.5))
                .foregroundStyle(DeskInk.secondary)
            TextField("", text: $text, prompt: Text("在知识库里找").foregroundColor(.white.opacity(0.4)))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(DeskInk.primary)
                .focused($focused)
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.white.opacity(0.4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.white.opacity(focused ? 0.2 : 0)))
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .animation(.easeOut(duration: 0.12), value: focused)
    }
}

/// 列表顺序:点开自绘菜单,当前那项打勾
private struct WikiOrderButton: View {
    @ObservedObject var model: WikiLibraryModel
    @ObservedObject var navigation: DesktopNavigation
    @State private var frame: CGRect = .zero

    private static let menuID = "wiki-library-order"
    private var open: Bool { navigation.rowMenu?.id == Self.menuID }

    var body: some View {
        Button {
            navigation.rowMenu = DeskMenuRequest(id: Self.menuID, anchor: frame, items: items)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down").font(.system(size: 10))
                Text(model.order.label).font(.system(size: 12))
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
            }
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .foregroundStyle(phase.hovering || open ? DeskInk.primary : DeskInk.secondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(open ? 0.1 : ButtonInk.fill(rest: 0, hover: 0.06, phase))))
                .contentShape(Rectangle())
        })
        .onDesktopRootFrameChange { frame = $0 }
        .accessibilityLabel("列表顺序，现在是\(model.order.label)")
    }

    private var items: [DeskMenuItem] {
        WikiLibrary.Order.allCases.map { order in
            DeskMenuItem(title: order.label, icon: order == model.order ? "checkmark" : "") { [model] in
                model.order = order
            }
        }
    }
}

private struct WikiPageRow: View {
    let page: WikiPageInfo
    let selected: Bool
    let showsKind: Bool
    let now: Date
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(page.title)
                    .font(.system(size: 13))
                    .foregroundStyle(DeskInk.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 8) {
                    Text(WikiLibrary.dateText(page.updated, now: now))
                    Spacer(minLength: 0)
                    if showsKind { Text(page.kind.label) }
                }
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.42))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(PhaseButtonStyle { label, phase in
            label
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? WaiInk.running.opacity(0.2)
                                   : Color.white.opacity(ButtonInk.fill(rest: 0, hover: 0.05, phase))))
                .contentShape(Rectangle())
        })
    }
}

// MARK: - 阅读区

private struct WikiPageReader: View {
    @ObservedObject var model: WikiLibraryModel
    let panel: RightPanelModel
    @ObservedObject private var themeStore = ThemeStore.shared

    var body: some View {
        if let page = model.selected {
            ScrollView(.vertical) {
                content(page)
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.top, 20)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
            }
            .id(page.id)   // 换一页从头读
            .environment(\.markdownTypography, .desktop)
            .environment(\.transcriptLinkRouter, linkRouter)
        } else {
            ZStack {
                Color.clear
                if !themeStore.active.isDefault {
                    ThemeSlotSwiftUIView(slotID: .wikiAndSpacesEmptyAndCss)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func content(_ page: WikiPageInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(page.title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(DeskInk.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(metaText(page))
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.45))
                .padding(.top, 4)
            if !page.summary.isEmpty {
                PlainSelectableText(text: page.summary, fontSize: 13.5, opacity: 0.66)
                    .padding(.top, 14)
            }
            MarkdownTextView(tail: model.markdown)
                .padding(.top, 16)
            if !page.questions.isEmpty {
                Text("这页能回答")
                    .font(.system(size: 12))
                    .foregroundStyle(DeskInk.secondary)
                    .padding(.top, 24)
                WikiChipFlow(spacing: 6) {
                    ForEach(page.questions.prefix(6), id: \.self) { question in
                        Text(question)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.white.opacity(0.78))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func metaText(_ page: WikiPageInfo) -> String {
        let time = WikiLibrary.dateText(page.updated)
        return page.kind == .you ? "只读，由画像生成，\(time)更新" : "\(page.kind.label)，\(time)更新"
    }

    /// 互链在这一页里跳;网址和文件路径照常进右侧面板,相对路径先按这页所在的目录找
    private var linkRouter: TranscriptLinkRouter {
        let folder = model.selected?.url.deletingLastPathComponent()
        return TranscriptLinkRouter(baseDirectories: [folder, model.root, FileManager.default.homeDirectoryForCurrentUser]
                                        .compactMap { $0 },
                                    panel: panel, openWikiPage: { [model] in model.open($0) })
    }
}

/// 一行排不下就换行;单项最宽不超过一行
private struct WikiChipFlow: SwiftUI.Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        let rows = arrange(subviews, width: width)
        let used = rows.flatMap { $0 }.map(\.frame.maxX).max() ?? 0
        let height = rows.last?.first?.frame.maxY ?? 0
        return CGSize(width: proposal.width ?? used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: LayoutSubviews, cache: inout ()) {
        for item in arrange(subviews, width: bounds.width).flatMap({ $0 }) {
            subviews[item.index].place(at: CGPoint(x: bounds.minX + item.frame.minX, y: bounds.minY + item.frame.minY),
                                       proposal: ProposedViewSize(item.frame.size))
        }
    }

    private func arrange(_ subviews: LayoutSubviews, width: CGFloat) -> [[(index: Int, frame: CGRect)]] {
        var rows: [[(index: Int, frame: CGRect)]] = []
        var row: [(index: Int, frame: CGRect)] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for (index, view) in subviews.enumerated() {
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                rows.append(row)
                row = []
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            row.append((index, CGRect(origin: CGPoint(x: x, y: y), size: size)))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        if !row.isEmpty { rows.append(row) }
        return rows
    }
}
