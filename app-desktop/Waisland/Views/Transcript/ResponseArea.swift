import SwiftUI

/// 会话区的独立 SwiftUI 更新边界。父级输入框、技能、语音等状态变化时只比较
/// TranscriptStore 对象身份，不再让长消息列表重新执行 body。
struct TranscriptSection: View, Equatable {
    @ObservedObject var transcript: TranscriptStore
    /// 审批卡悬浮时的正文底部留白（= 卡高）。走 scroll content margin 而非 padding：
    /// padding 会抬高整块的最小高度，把顶栏挤出窗口。
    var bottomInset: CGFloat = 0
    /// 用户消息少于这么多条时不画定位栅栏。主窗口传 2:宽版里孤零零一格刻度读不出是栅栏。
    var minimumFenceItems = 1
    /// 主窗口传 `.desktop`:栅栏贴会话区左缘,hover 出卡片
    var fenceStyle: UserFenceRail.Style = .island
    /// 非空时滚动区铺满整块会话区,消息栏按这个宽度居中(主窗口用,栅栏才能贴到左缘)
    var contentWidth: CGFloat?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.transcript === rhs.transcript && lhs.bottomInset == rhs.bottomInset
            && lhs.minimumFenceItems == rhs.minimumFenceItems && lhs.fenceStyle == rhs.fenceStyle
            && lhs.contentWidth == rhs.contentWidth
    }

    var body: some View {
        if !transcript.messages.isEmpty {
            ResponseArea(transcript: transcript, bottomInset: bottomInset, minimumFenceItems: minimumFenceItems,
                         fenceStyle: fenceStyle, contentWidth: contentWidth)
        }
    }
}

/// 展开态的可滚动会话记录。只渲染 `TranscriptStore.window` 那一段（默认最近 20 条），
/// 顶端上拉或点提示行再往前放一页；流式跟随按 100ms 合并。
/// 右侧挂用户消息定位栅栏：只画窗口内的消息，点击跳转、hover 预览，当前位置由滚动几何驱动。
struct ResponseArea: View {
    @ObservedObject var transcript: TranscriptStore
    @State private var pinnedToBottom = true
    @State private var scrollPending = false
    /// 帧级几何暂存 + 当前刻度载体。用普通 @State 持有引用而**不订阅**：
    /// 滚动回调逐帧写入 minYs/metrics 不触发任何重算；跨越消息边界时只有
    /// 观察它的 UserFenceRail 重算，会话区 body 不动（快速甩动连续跨界不再逐次全量重算）。
    @State private var fenceGeometry = FenceGeometryStore()
    /// 顶端上拉翻阅的手势状态；只有提示行观察它。
    @State private var pager = EarlierHistoryPager()
    /// AppKit 滚动控制器与动作桥（普通 @State 引用，避免重建滚动树）。
    @State private var scrollController = TranscriptScrollController()
    @State private var actionBridge = TranscriptActionBridge()

    /// 正文底部留白（审批卡悬浮时 = 卡高），见 TranscriptSection.bottomInset。
    let bottomInset: CGFloat
    /// 见 TranscriptSection.minimumFenceItems。
    let minimumFenceItems: Int
    /// 见 TranscriptSection.fenceStyle / contentWidth。
    let fenceStyle: UserFenceRail.Style
    let contentWidth: CGFloat?
    /// 定宽列(主窗口)两侧至少留这么宽:会话区变窄时列不贴边;输入框用同一值,两者左右对齐。
    static let columnMargin: CGFloat = 48

    init(transcript: TranscriptStore, bottomInset: CGFloat = 0, minimumFenceItems: Int = 1,
         fenceStyle: UserFenceRail.Style = .island, contentWidth: CGFloat? = nil) {
        self.transcript = transcript
        self.bottomInset = bottomInset
        self.minimumFenceItems = minimumFenceItems
        self.fenceStyle = fenceStyle
        self.contentWidth = contentWidth
    }

    var body: some View {
        let _ = transcript.windowAnchorID
        let _ = transcript.latestPageStart
        let window = transcript.window
        let fenceItems = UserFenceRail.items(from: window.messages)

        HStack(alignment: .center, spacing: 4) {
            TranscriptScrollContainer(
                transcript: transcript,
                bottomInset: bottomInset,
                fenceStyle: fenceStyle,
                contentWidth: contentWidth,
                fenceGeometry: fenceGeometry,
                pager: pager,
                scrollController: scrollController,
                actionBridge: actionBridge,
                pinnedToBottom: $pinnedToBottom
            )
            // 只订阅 revision 的事件流,不把流式状态当作 body 依赖:否则每次 token 合并
            // (80ms)都会让整个会话区 body、栅栏刻度一并重算。
            .onReceive(transcript.streaming.$revision.removeDuplicates()) { _ in
                guard pinnedToBottom, !scrollPending, !transcript.messages.isEmpty else { return }
                scrollPending = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    scrollPending = false
                    // 用户正在拖选正文时不贴底:内容在指针下被推走,选区会扩到别的行。
                    if pinnedToBottom, !SelectableMarkdownTextView.isAnySelectionDragActive {
                        scrollController.scrollToBottom()
                    }
                }
            }
            .onAppear {
                pinnedToBottom = true
                transcript.noteViewport(atBottom: true)
                DispatchQueue.main.async {
                    scrollController.scrollToBottom()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .islandTranscriptScrollToTop)) { _ in
                scrollController.scrollToTop()
            }
            // 任务卡「定位」:只在目标消息在当前页内时跳,不在页内的不强行翻页。
            .onReceive(NotificationCenter.default.publisher(for: .islandTranscriptRevealMessage)) { note in
                guard let id = note.object as? UUID,
                      transcript.window.messages.contains(where: { $0.id == id }) else { return }
                pinnedToBottom = false
                transcript.noteViewport(atBottom: false)
                scrollController.scrollToMessage(id, anchor: .center)
            }
            if fenceStyle == .island, !fenceItems.isEmpty, fenceItems.count >= minimumFenceItems {
                fenceRail(fenceItems)
            }
        }
        .overlay(alignment: .leading) {
            if fenceStyle == .desktop, !fenceItems.isEmpty, fenceItems.count >= minimumFenceItems {
                fenceRail(fenceItems)
                    .padding(.leading, 14)
                    .sidebarLeadingRail()   // 贴左缘:左面板收起跟到新左缘,右面板收展保持原位
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: .islandTranscriptNeedsRebuild)) { _ in
            scrollController.rebuildAll()
        }
    }

    private func fenceRail(_ items: [UserFenceItem]) -> some View {
        UserFenceRail(
            items: items,
            style: fenceStyle,
            state: fenceGeometry,
            onSelect: { id in
                // 这里先摘了贴底标记,滚动几何回调看不到翻转,得自己告诉 store;
                // 否则复位计时照走,读到一半窗口缩回一页。
                pinnedToBottom = false
                transcript.noteViewport(atBottom: false)
                // 顶部对齐：让目标消息顶边落在焦点线之上，刻度才会点亮它本身。
                scrollController.scrollToMessage(id, anchor: .top)
            }
        )
    }
}
