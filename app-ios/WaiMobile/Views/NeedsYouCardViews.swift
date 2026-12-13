import SwiftUI
import UIKit
import WaiMobileCore

// MARK: - 审批卡

struct ApprovalCardView: View {
    let approval: BridgeApprovalDTO
    let isResolving: Bool
    let onDecide: (Bool) -> Void
    var onOpenTarget: ((String) -> Void)? = nil
    var maxCommandHeight: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(WaiMobileInk.waiting)
                    .frame(width: 8, height: 8)
                Text(approval.sourceName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineLimit(1)
                Text(kindLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.waiting)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(WaiMobileInk.waiting.opacity(0.16)))
                Spacer(minLength: 0)
                if let targetId = approval.targetId, let onOpenTarget {
                    Button("查看") { onOpenTarget(targetId) }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WaiMobileInk.running)
                }
            }

            if let email = approval.emailPreview {
                EmailPreviewBox(preview: email)
            } else {
                if let subject = approval.subject, !subject.isEmpty {
                    Text(subject)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WaiMobileInk.primaryText)
                }
                if let maxCommandHeight {
                    ViewThatFits(in: .vertical) {
                        commandTextView
                            .fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            commandTextView
                        }
                        .frame(height: maxCommandHeight)
                    }
                    .frame(maxHeight: maxCommandHeight)
                } else {
                    commandTextView
                }
            }

            if let cwd = approval.cwd, !cwd.isEmpty {
                Label(cwd, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let reason = approval.reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isResolving {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WaiMobileInk.waiting)
                    Text("已提交，等待 Mac 确认同步…")
                        .font(.caption)
                        .foregroundStyle(WaiMobileInk.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 10) {
                    Button {
                        onDecide(false)
                    } label: {
                        Text("拒绝")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(WaiMobileInk.danger)

                    Button {
                        onDecide(true)
                    } label: {
                        Text("允许")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WaiMobileInk.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WaiMobileInk.done)
                }
            }
        }
        .padding(15)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.waiting.opacity(0.32)))
    }

    private var commandTextView: some View {
        Text(approval.command)
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(WaiMobileInk.primaryText)
            .textSelection(.enabled)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(WaiMobileInk.surface))
    }

    private var kindLabel: String {
        switch approval.kind {
        case "command": return "执行命令"
        case "fileChange": return "修改文件"
        case "permissions": return "申请权限"
        case "mcp": return "工具调用"
        default: return approval.kind
        }
    }
}

private struct EmailPreviewBox: View {
    let preview: BridgeEmailPreview

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: preview.isDraft ? "doc.text" : "envelope.fill")
                    .foregroundStyle(WaiMobileInk.running)
                Text(preview.subject.isEmpty ? "（无主题）" : preview.subject)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if preview.isDraft {
                    Text("草稿")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(WaiMobileInk.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
            }

            Text("收件人：\(preview.to.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(WaiMobileInk.secondaryText)
                .lineLimit(2)

            if preview.ccCount > 0 || preview.bccCount > 0 || preview.attachmentCount > 0 {
                HStack(spacing: 10) {
                    if preview.ccCount > 0 { Text("抄送 \(preview.ccCount)") }
                    if preview.bccCount > 0 { Text("密送 \(preview.bccCount)") }
                    if preview.attachmentCount > 0 { Text("附件 \(preview.attachmentCount)") }
                }
                .font(.caption2)
                .foregroundStyle(WaiMobileInk.tertiaryText)
            }

            if !preview.bodyExcerpt.isEmpty {
                Text(preview.bodyExcerpt)
                    .font(.footnote)
                    .foregroundStyle(WaiMobileInk.primaryText.opacity(0.88))
                    .lineLimit(5)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WaiMobileInk.surface))
    }
}

// MARK: - 问答卡与凭证安全拦截卡

struct QuestionCardView: View {
    private static let customOption = "\u{E010}custom"

    let item: BridgeUserInputDTO
    let onSubmit: ([String: [String]]) -> Void
    let onDeferToMac: () -> Void
    let onDeclineRestricted: () -> Void
    var maxBodyHeight: CGFloat? = nil

    @State private var selectedOptions: [String: String] = [:]
    @State private var customAnswers: [String: String] = [:]
    @State private var page = 0
    @State private var confirmDecline = false
    @State private var autoAdvanceTask: Task<Void, Never>?
    @FocusState private var focusedQuestionID: String?

    private var isPaged: Bool { item.questions.count > 1 }

    private var currentPage: Int {
        guard !item.questions.isEmpty else { return 0 }
        return min(max(page, 0), item.questions.count - 1)
    }

    private var isLastPage: Bool {
        currentPage >= max(0, item.questions.count - 1)
    }

    private var currentQuestion: BridgeUserInputQuestion? {
        guard item.questions.indices.contains(currentPage) else { return item.questions.first }
        return item.questions[currentPage]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: item.restrictedOnMobile ? "lock.shield.fill" : "questionmark.bubble.fill")
                    .foregroundStyle(WaiMobileInk.waiting)
                Text(item.sourceName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineLimit(1)
                Text(item.restrictedOnMobile ? "本机凭证" : "等你回答")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.waiting)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(WaiMobileInk.waiting.opacity(0.16)))
                Spacer(minLength: 0)
                if !item.restrictedOnMobile && isPaged {
                    Text("\(currentPage + 1) / \(item.questions.count)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(WaiMobileInk.secondaryText)
                }
            }

            if item.restrictedOnMobile {
                restrictedContent
            } else {
                standardQuestionContent
            }
        }
        .padding(15)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.waiting.opacity(0.28)))
        .onChange(of: item.id) { _, _ in
            autoAdvanceTask?.cancel()
            autoAdvanceTask = nil
            page = 0
            selectedOptions = [:]
            customAnswers = [:]
            focusedQuestionID = nil
        }
        .onDisappear {
            autoAdvanceTask?.cancel()
            autoAdvanceTask = nil
        }
        .confirmationDialog("拒绝提供此凭证？", isPresented: $confirmDecline, titleVisibility: .visible) {
            Button("拒绝提供", role: .destructive) { onDeclineRestricted() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("拒绝后会立刻撤掉 Mac 上的凭证卡，并通知智能体用户不提供该凭证。")
        }
    }

    private var restrictedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let q = item.questions.first {
                if !q.header.isEmpty {
                    Text(q.header)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WaiMobileInk.primaryText)
                }
                if !q.question.isEmpty {
                    Text(q.question)
                        .font(.footnote)
                        .foregroundStyle(WaiMobileInk.secondaryText)
                }
            }
            Text(item.restrictedReason ?? "密码与密钥不会经过中转发送到移动端，请在 Mac 上完成填写或授权。")
                .font(.caption)
                .foregroundStyle(WaiMobileInk.waiting)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(WaiMobileInk.waiting.opacity(0.10)))

            HStack(spacing: 10) {
                Button {
                    onDeferToMac()
                } label: {
                    Text("回 Mac 处理")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.running)

                Button {
                    confirmDecline = true
                } label: {
                    Text("拒绝提供")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(WaiMobileInk.danger)
            }
        }
    }

    private var standardQuestionContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isPaged {
                progressSegments
            }

            pagedBodyArea

            Rectangle()
                .fill(WaiMobileInk.hairline)
                .frame(height: 1)

            questionFooter
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    guard isPaged else { return }
                    let dx = value.translation.width
                    let dy = value.translation.height
                    guard abs(dx) > 48, abs(dx) > abs(dy) * 1.5 else { return }
                    if dx < 0, currentPage + 1 < item.questions.count {
                        go(to: currentPage + 1)
                    } else if dx > 0, currentPage > 0 {
                        go(to: currentPage - 1)
                    }
                }
        )
    }

    /// 以全部题页的最大高度锁齐容器，超出视口上限时改为等高内滚，切页全程零跳动。
    @ViewBuilder
    private var pagedBodyArea: some View {
        if let maxBodyHeight {
            ViewThatFits(in: .vertical) {
                uniformHeightPages
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    if let q = currentQuestion {
                        questionPageView(q, interactive: true)
                    }
                }
                .id(currentQuestion?.id)
                .frame(height: maxBodyHeight)
            }
            .frame(maxHeight: maxBodyHeight)
        } else {
            uniformHeightPages
        }
    }

    private var uniformHeightPages: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(item.questions.enumerated()), id: \.element.id) { idx, q in
                let isActive = idx == currentPage
                questionPageView(q, interactive: isActive)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: currentPage)
    }

    private var progressSegments: some View {
        HStack(spacing: 4) {
            ForEach(Array(item.questions.enumerated()), id: \.element.id) { idx, q in
                Button {
                    go(to: idx)
                } label: {
                    Capsule()
                        .fill(segmentColor(index: idx, question: q))
                        .frame(height: 3.5)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("第 \(idx + 1) 题")
            }
        }
    }

    @ViewBuilder
    private func questionPageView(_ q: BridgeUserInputQuestion, interactive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(WaiMobileInk.standby)
                    .frame(width: 5, height: 5)
                Text(q.header.isEmpty ? q.question : q.header)
                    .font(q.header.isEmpty ? .subheadline.weight(.medium) : .caption.weight(.semibold))
                    .foregroundStyle(q.header.isEmpty ? WaiMobileInk.primaryText : WaiMobileInk.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !q.header.isEmpty {
                Text(q.question)
                    .font(.subheadline)
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if q.options.isEmpty {
                customInputBox(for: q.id, interactive: interactive, highlightBorder: false)
            } else {
                VStack(spacing: 6) {
                    ForEach(q.options, id: \.label) { opt in
                        optionRow(
                            label: opt.label,
                            description: opt.description,
                            picked: selectedOptions[q.id] == opt.label
                        ) {
                            pick(question: q, value: opt.label)
                        }
                    }

                    optionRow(
                        label: "其他（自定义回答）",
                        description: "预设都不合适时，自己写一句",
                        picked: isCustom(q)
                    ) {
                        pick(question: q, value: Self.customOption)
                    }

                    if isCustom(q) {
                        customInputBox(for: q.id, interactive: interactive, highlightBorder: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func customInputBox(for questionID: String, interactive: Bool, highlightBorder: Bool) -> some View {
        Group {
            if interactive {
                TextField("写下你的回答…", text: customTextBinding(for: questionID), axis: .vertical)
                    .lineLimit(1...4)
                    .font(.footnote)
                    .focused($focusedQuestionID, equals: questionID)
            } else {
                Text(customAnswers[questionID]?.isEmpty == false ? (customAnswers[questionID] ?? "") : "写下你的回答…")
                    .font(.footnote)
                    .foregroundStyle(WaiMobileInk.tertiaryText)
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(WaiMobileInk.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(highlightBorder ? WaiMobileInk.standby.opacity(0.45) : Color.clear)
        )
    }

    private func optionRow(
        label: String,
        description: String,
        picked: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked ? WaiMobileInk.standby : WaiMobileInk.mute)
                VStack(alignment: .leading, spacing: 2) {
                    Text(label)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(WaiMobileInk.primaryText)
                        .multilineTextAlignment(.leading)
                    if !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(WaiMobileInk.secondaryText)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(picked ? WaiMobileInk.standby.opacity(0.14) : WaiMobileInk.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(picked ? WaiMobileInk.standby.opacity(0.45) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private var questionFooter: some View {
        HStack(spacing: 10) {
            if isPaged && currentPage > 0 {
                Button {
                    go(to: currentPage - 1)
                } label: {
                    Text("上一题")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.bordered)
                .tint(WaiMobileInk.mute)
            }

            if isPaged && isLastPage && !allAnswered, let missing = firstUnansweredIndex, missing != currentPage {
                Button {
                    go(to: missing)
                } label: {
                    Text("第 \(missing + 1) 题未答")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WaiMobileInk.waiting)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)

            if isPaged && !isLastPage {
                let answeredNow = currentQuestion.map(isAnswered) == true
                Button {
                    go(to: currentPage + 1)
                } label: {
                    Text("下一题")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(answeredNow ? Color.white : WaiMobileInk.primaryText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .tint(answeredNow ? WaiMobileInk.running : WaiMobileInk.surface)
            } else {
                Button {
                    submitAnswers()
                } label: {
                    Text("提交回答")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(allAnswered ? WaiMobileInk.onAccent : WaiMobileInk.secondaryText)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.standby)
                .disabled(!allAnswered)
            }
        }
    }

    private func customTextBinding(for questionID: String) -> Binding<String> {
        Binding(
            get: { customAnswers[questionID] ?? "" },
            set: { customAnswers[questionID] = $0 }
        )
    }

    private func isCustom(_ q: BridgeUserInputQuestion) -> Bool {
        selectedOptions[q.id] == Self.customOption
    }

    private func trimmedText(_ id: String) -> String {
        (customAnswers[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isAnswered(_ q: BridgeUserInputQuestion) -> Bool {
        if q.options.isEmpty || isCustom(q) {
            return !trimmedText(q.id).isEmpty
        }
        return selectedOptions[q.id] != nil
    }

    private var allAnswered: Bool {
        !item.questions.isEmpty && item.questions.allSatisfy(isAnswered)
    }

    private var firstUnansweredIndex: Int? {
        item.questions.firstIndex { !isAnswered($0) }
    }

    private func segmentColor(index: Int, question: BridgeUserInputQuestion) -> Color {
        if index == currentPage { return Color.white.opacity(0.85) }
        if isAnswered(question) { return WaiMobileInk.standby }
        return Color.white.opacity(0.14)
    }

    private func go(to index: Int) {
        guard index != currentPage, item.questions.indices.contains(index) else { return }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        focusedQuestionID = nil
        withAnimation(.easeInOut(duration: 0.18)) {
            page = index
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func pick(question q: BridgeUserInputQuestion, value: String) {
        let wasCustom = isCustom(q)
        selectedOptions[q.id] = value
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        if value == Self.customOption {
            focusedQuestionID = q.id
            return
        }
        if wasCustom {
            focusedQuestionID = nil
        }

        // 预设单选后短暂停留并自动翻到下一题，保持与桌面端问答卡一致的节奏。
        let originPage = currentPage
        guard isPaged, originPage + 1 < item.questions.count else { return }
        autoAdvanceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled, currentPage == originPage, selectedOptions[q.id] == value else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                page = originPage + 1
            }
        }
    }

    private func submitAnswers() {
        guard allAnswered else { return }
        autoAdvanceTask?.cancel()
        autoAdvanceTask = nil
        focusedQuestionID = nil
        var answers: [String: [String]] = [:]
        for q in item.questions {
            if let sel = selectedOptions[q.id], sel != Self.customOption {
                answers[q.id] = [sel]
            } else {
                let typed = trimmedText(q.id)
                if !typed.isEmpty { answers[q.id] = [typed] }
            }
        }
        onSubmit(answers)
    }
}

// MARK: - 受阻工单 / 知识库投稿 / 外部智能体

struct StuckTicketCardView: View {
    let ticket: BridgeNeedsYouTicketDTO
    let onOpen: () -> Void
    let onEndTicket: () -> Void

    @State private var confirmEnd = false

    private var isFailed: Bool { ticket.stage == "needs_you/failed" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isFailed ? WaiMobileInk.danger : WaiMobileInk.waiting)
                    .frame(width: 8, height: 8)
                Text("工单「\(ticket.title)」")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineLimit(1)
                Text(isFailed ? "失败" : "受阻")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isFailed ? WaiMobileInk.danger : WaiMobileInk.waiting)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill((isFailed ? WaiMobileInk.danger : WaiMobileInk.waiting).opacity(0.16)))
                Spacer(minLength: 0)
            }

            if !ticket.summary.isEmpty {
                Text(ticket.summary)
                    .font(.footnote)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .lineLimit(3)
            }

            HStack(spacing: 10) {
                Button {
                    onOpen()
                } label: {
                    Text("去追问")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(WaiMobileInk.running)

                Button {
                    confirmEnd = true
                } label: {
                    Text("终止工单")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                .tint(WaiMobileInk.danger)
            }
        }
        .padding(15)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.hairline))
        .confirmationDialog("终止工单「\(ticket.title)」？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("终止工单", role: .destructive) { onEndTicket() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将中止工单并回收 bot 进程，历史记录仍保留在 Mac 端。")
        }
    }
}

struct WikiHeldCardView: View {
    let item: BridgeWikiHeldDTO
    var isResolving: Bool = false
    let onDecide: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "book.closed.fill")
                    .foregroundStyle(WaiMobileInk.running)
                Text("投稿「\(item.title)」")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(item.agent)
                    .font(.caption2)
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }

            if item.changedLater {
                Text("注意：该页面后来已被其他投稿修改")
                    .font(.caption)
                    .foregroundStyle(WaiMobileInk.waiting)
            }

            if !item.summaryExcerpt.isEmpty {
                Text(item.summaryExcerpt)
                    .font(.footnote)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .lineLimit(4)
            }

            if isResolving {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("等待 Mac 处理…")
                        .font(.footnote)
                        .foregroundStyle(WaiMobileInk.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 10) {
                    Button {
                        onDecide(false)
                    } label: {
                        Text("不收录")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                    .tint(WaiMobileInk.mute)

                    Button {
                        onDecide(true)
                    } label: {
                        Text("收录")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WaiMobileInk.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WaiMobileInk.done)
                }
            }
        }
        .padding(15)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.hairline))
    }
}

struct ExternalAgentCardView: View {
    let item: BridgeExternalAgentDTO

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(WaiMobileInk.waiting)
                    .frame(width: 8, height: 8)
                Text("\(item.agentName) · \(item.place)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.primaryText)
                Spacer(minLength: 0)
                Text("回 Mac 处理")
                    .font(.caption2)
                    .foregroundStyle(WaiMobileInk.secondaryText)
            }
            if let waitingFor = item.waitingFor, !waitingFor.isEmpty {
                Text(waitingFor)
                    .font(.footnote)
                    .foregroundStyle(WaiMobileInk.secondaryText)
                    .lineLimit(2)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(WaiMobileInk.hairline))
    }
}
