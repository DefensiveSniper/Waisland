import SwiftUI
import WaiMobileCore

/// 对话追流与插话页：支持主会话、侧聊、科研会话与活跃工单，含内联审批/问答、折叠步骤条与系统语音听写。
struct ChatDetailView: View {
    @Bindable var model: MobileBridgeModel
    let targetId: String

    @State private var draftText = ""
    @State private var stepsExpanded = false
    @State private var confirmEndTicket = false
    @State private var dictation = SpeechDictationController()
    @Namespace private var composerGlassSpace
    @State private var followsBottom = true
    @State private var showsJumpToBottom = false
    @State private var suppressScrollTrackingUntil = Date.distantPast
    @State private var jumpPending = false
    @State private var bottomBarHeight: CGFloat = 0

    private static let bottomAnchorID = "chat-bottom-anchor"

    private var sessionInfo: BridgeSessionInfo? {
        model.inbox.sessions.first { $0.targetId == targetId }
    }

    private var transcript: BridgeTargetTranscript {
        model.transcripts.transcript(for: targetId)
    }

    private var isTicket: Bool { targetId.hasPrefix("ticket:") }
    private var ticketId: String? {
        isTicket ? String(targetId.dropFirst(7)) : nil
    }

    private var isBusy: Bool {
        sessionInfo?.busy == true || transcript.phase == "running"
    }

    private var inlineApprovals: [BridgeApprovalDTO] {
        model.inbox.approvals.filter { $0.targetId == targetId }
    }

    private var inlineQuestions: [BridgeUserInputDTO] {
        model.inbox.visibleQuestions.filter { $0.targetId == targetId }
    }

    private var hasPendingCard: Bool {
        !inlineApprovals.isEmpty || !inlineQuestions.isEmpty
    }

    var body: some View {
        GeometryReader { geo in
            // 卡片主体高度上限随视口与键盘高度联动，既防跳动又不挤占消息与输入栏。
            let cardBodyCap = max(120, min(300, geo.size.height * 0.42))

            VStack(spacing: 0) {
                if isBusy || transcript.activityText != nil || !transcript.steps.isEmpty {
                    liveActivityHeader
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if model.loadingHistoryTargets.contains(targetId) && transcript.messages.isEmpty {
                                WaiSkeletonChatRows()
                            } else if transcript.messages.isEmpty && !hasPendingCard {
                                Text("开始发消息或直接插话，Mac 端会实时同步。")
                                    .font(.footnote)
                                    .foregroundStyle(WaiMobileInk.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.top, 36)
                            } else {
                                ForEach(transcript.messages) { msg in
                                    messageBubble(msg)
                                        .id(msg.id)
                                }
                            }

                            if let err = transcript.lastError, !err.isEmpty {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.octagon.fill")
                                        .foregroundStyle(WaiMobileInk.danger)
                                    Text(err)
                                        .font(.caption)
                                        .foregroundStyle(WaiMobileInk.primaryText)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(WaiMobileInk.danger.opacity(0.14)))
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomAnchorID)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .defaultScrollAnchor(.bottom)
                    .scrollDismissesKeyboard(.interactively)
                    // safeAreaBar 让输入栏参与系统滚动边缘模糊，消息滚到底下时与顶部导航栏同样柔化
                    .scrollEdgeEffectStyle(.soft, for: .vertical)
                    .safeAreaBar(edge: .bottom, spacing: 0) {
                        VStack(spacing: 0) {
                            if hasPendingCard {
                                pendingCardDock(maxBodyHeight: cardBodyCap)
                            }
                            composerBar
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomBarHeight = $0 }
                    }
                    .onScrollGeometryChange(for: ChatScrollMetrics.self) { g in
                        let offset = g.contentOffset.y + g.contentInsets.top
                        let maxOffset = max(0, g.contentSize.height - g.containerSize.height)
                        return ChatScrollMetrics(offset: offset, distanceToBottom: max(0, maxOffset - offset))
                    } action: { old, new in
                        handleScrollChange(old: old, new: new)
                    }
                    .overlay(alignment: .bottom) {
                        if showsJumpToBottom {
                            jumpToBottomButton { jumpToBottom(proxy) }
                                .padding(.bottom, bottomBarHeight + 12)
                                .transition(.scale(scale: 0.6).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(duration: 0.3, bounce: 0.2), value: showsJumpToBottom)
                    // 往上翻看时不被新内容拽回底部；自己发出的消息仍直接跟到底
                    .onChange(of: transcript.messages.count) { _, _ in
                        if followsBottom || transcript.messages.last?.role == "user" {
                            scrollToBottom(proxy, animated: true)
                        }
                    }
                    .onChange(of: transcript.messages.last?.text.count ?? 0) { _, _ in
                        if followsBottom { scrollToBottom(proxy, animated: false) }
                    }
                    .onChange(of: inlineApprovals.map(\.id)) { _, _ in
                        scrollToBottom(proxy, animated: true)
                    }
                    .onChange(of: inlineQuestions.map(\.id)) { _, _ in
                        scrollToBottom(proxy, animated: true)
                    }
                    .onChange(of: model.loadingHistoryTargets.contains(targetId)) { _, isLoading in
                        if !isLoading { scrollToBottom(proxy, animated: false) }
                    }
                }
            }
        }
        // 底色铺进键盘区，键盘顶部圆角外才不会露出窗口的纯黑
        .background { WaiMobileInk.window.ignoresSafeArea() }
        .navigationTitle(sessionInfo?.title ?? (isTicket ? "工单详情" : "会话"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if isBusy {
                    Button {
                        model.stopTurn(targetId: targetId)
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(WaiMobileInk.danger)
                    }
                }
                if let ticketId {
                    Button("终止") {
                        confirmEndTicket = true
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.danger)
                    .confirmationDialog("终止该工单？", isPresented: $confirmEndTicket, titleVisibility: .visible) {
                        Button("终止工单", role: .destructive) { model.endTicket(ticketId: ticketId) }
                        Button("取消", role: .cancel) {}
                    }
                }
            }
        }
        .onAppear {
            model.requestHistory(targetId: targetId)
            model.beginViewing(targetId: targetId)
        }
        .onDisappear {
            model.endViewing(targetId: targetId)
            if dictation.isListening { dictation.stop() }
        }
    }

    /// 贴底停靠区：与桌面端一致，待决审批/问答卡固定在输入栏上方，翻页不牵动消息区滚动。
    @ViewBuilder
    private func pendingCardDock(maxBodyHeight: CGFloat) -> some View {
        VStack(spacing: 10) {
            if let approval = inlineApprovals.first {
                ApprovalCardView(
                    approval: approval,
                    isResolving: model.inbox.isResolvingApproval(approval.id),
                    onDecide: { model.decideApproval(approval, approve: $0) },
                    maxCommandHeight: min(140, maxBodyHeight * 0.6)
                )
                .id("approval:\(approval.id)")
            } else if let question = inlineQuestions.first {
                QuestionCardView(
                    item: question,
                    onSubmit: { model.submitUserInput(question, answers: $0) },
                    onDeferToMac: { model.deferQuestionToMac(question) },
                    onDeclineRestricted: { model.declineRestrictedQuestion(question) },
                    maxBodyHeight: maxBodyHeight
                )
                .id("question:\(question.id.uuidString)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(WaiMobileInk.window)
        .overlay(alignment: .top) {
            Rectangle().fill(WaiMobileInk.hairline).frame(height: 1)
        }
    }

    private var liveActivityHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if !transcript.steps.isEmpty {
                    withAnimation(.easeInOut(duration: 0.18)) { stepsExpanded.toggle() }
                }
            } label: {
                HStack(spacing: 8) {
                    Circle().fill(WaiMobileInk.running).frame(width: 7, height: 7)
                    Text(transcript.activityText ?? transcript.steps.last?.title ?? "正在执行…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WaiMobileInk.primaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !transcript.steps.isEmpty {
                        Text("\(transcript.steps.count) 步")
                            .font(.caption2)
                            .foregroundStyle(WaiMobileInk.secondaryText)
                        Image(systemName: stepsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(WaiMobileInk.secondaryText)
                    }
                }
            }
            .buttonStyle(.plain)

            if stepsExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(transcript.steps) { step in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(stepColor(step.state))
                                .frame(width: 6, height: 6)
                            Text(step.title)
                                .font(.caption2)
                                .foregroundStyle(WaiMobileInk.secondaryText)
                                .lineLimit(1)
                            if let detail = step.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(WaiMobileInk.tertiaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(WaiMobileInk.card)
        .overlay(alignment: .bottom) {
            Rectangle().fill(WaiMobileInk.hairline).frame(height: 1)
        }
    }

    @ViewBuilder
    private func messageBubble(_ msg: BridgeTranscriptEntry) -> some View {
        let isUser = msg.role == "user"
        if isUser {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .leading, spacing: 4) {
                    MarkdownMessageView(text: msg.text, isUserBubble: true, isStreaming: false)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(WaiMobileInk.running)
                )
            }
        } else {
            let isStreamingMsg = msg.isStreaming || (isBusy && msg.id == transcript.messages.last?.id)
            let segments = MarkdownBubbleChunker.split(msg.text, isStreaming: isStreamingMsg)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                    let isFirst = idx == 0
                    let isLast = idx == segments.count - 1
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            MarkdownMessageView(segment: segment, isUserBubble: false)
                                .textSelection(.enabled)
                            if isLast && msg.truncated {
                                Text("正文过长已截断，完整内容请在 Mac 查看")
                                    .font(.caption2)
                                    .foregroundStyle(WaiMobileInk.tertiaryText)
                            }
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .background(
                            assistantBubbleShape(
                                count: segments.count,
                                isFirst: isFirst,
                                isLast: isLast
                            )
                            .fill(WaiMobileInk.card)
                        )
                        Spacer(minLength: 24)
                    }
                }
            }
        }
    }

    /// 同轮多气泡内侧收紧为 6pt 圆角，视觉上自然归为一组。
    private func assistantBubbleShape(count: Int, isFirst: Bool, isLast: Bool) -> UnevenRoundedRectangle {
        guard count > 1 else {
            return UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 16,
                bottomTrailingRadius: 16,
                topTrailingRadius: 16,
                style: .continuous
            )
        }
        return UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? 16 : 6,
            bottomLeadingRadius: isLast ? 16 : 6,
            bottomTrailingRadius: 16,
            topTrailingRadius: 16,
            style: .continuous
        )
    }

    private var composerBar: some View {
        VStack(spacing: 6) {
            if let voiceErr = dictation.errorMessage {
                Text(voiceErr)
                    .font(.caption2)
                    .foregroundStyle(WaiMobileInk.waiting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
            }

            // 同一容器内的玻璃互相融合，发送按钮从语音按钮里液态分离出来
            GlassEffectContainer(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(isBusy ? "运行中插话或排队…" : "输入消息…", text: $draftText, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .glassEffectID("field", in: composerGlassSpace)

                Button {
                    dictation.toggle(currentText: draftText) { updated in
                        draftText = updated
                    }
                } label: {
                    Image(systemName: dictation.isListening ? "waveform" : "mic.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(dictation.isListening ? WaiMobileInk.danger : WaiMobileInk.secondaryText)
                        .frame(width: 40, height: 40)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("mic", in: composerGlassSpace)

                if hasDraft {
                    Button {
                        sendCurrentDraft()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(WaiMobileInk.running.opacity(canSend ? 1 : 0.4)).interactive(), in: .circle)
                    .glassEffectID("send", in: composerGlassSpace)
                    .disabled(!canSend)
                }
            }
            }
            .animation(.spring(duration: 0.35, bounce: 0.2), value: hasDraft)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    /// 与手表同一节奏：到底收起并恢复跟随，往下滑浮出回底按钮，往上翻收起
    private func handleScrollChange(old: ChatScrollMetrics, new: ChatScrollMetrics) {
        guard Date() >= suppressScrollTrackingUntil || new.distanceToBottom <= 28 else { return }
        if new.distanceToBottom <= 28 {
            jumpPending = false
            followsBottom = true
            showsJumpToBottom = false
            return
        }
        let delta = new.offset - old.offset
        if delta < -2.5 {
            followsBottom = false
            showsJumpToBottom = false
        } else if delta > 2.5 {
            followsBottom = false
            showsJumpToBottom = true
        }
    }

    private func jumpToBottomButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WaiMobileInk.primaryText)
                .frame(width: 38, height: 38)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("回到底部")
    }

    private var hasDraft: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        model.isIslandOnline && hasDraft
    }

    /// 减速惯性中的滚动指令会被忽略，所以分几拍补跳，直到真正到底为止
    private func jumpToBottom(_ proxy: ScrollViewProxy) {
        jumpPending = true
        suppressScrollTrackingUntil = Date().addingTimeInterval(0.8)
        followsBottom = true
        showsJumpToBottom = false
        for delay in [0, 0.08, 0.2, 0.4, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard jumpPending else { return }
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func sendCurrentDraft() {
        if dictation.isListening { dictation.stop() }
        let text = draftText
        draftText = ""
        model.sendMessage(to: targetId, text: text)
    }

    private func stepColor(_ state: String) -> Color {
        switch state {
        case "running", "background": return WaiMobileInk.running
        case "done": return WaiMobileInk.done
        case "failed", "interrupted": return WaiMobileInk.danger
        default: return WaiMobileInk.mute
        }
    }
}

private struct ChatScrollMetrics: Equatable {
    let offset: CGFloat
    let distanceToBottom: CGFloat
}
