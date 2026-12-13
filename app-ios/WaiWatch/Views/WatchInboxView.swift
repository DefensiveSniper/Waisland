import SwiftUI
import WaiMobileCore

/// Apple Watch 首页（方案 B · OLED 极黑呼吸态）：纯黑融边，状态由像素精灵与环境光表达，横排双胶囊盲按审批。
struct WatchInboxView: View {
    @Bindable var model: WatchBridgeModel
    let onOpenMainChat: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var connectingPulse = false

    private var isDirectNegotiating: Bool {
        guard model.activeChannel == .direct else { return false }
        switch model.directState {
        case .connecting, .handshaking, .pairing: return true
        default: return false
        }
    }

    private var ambientAccent: Color {
        if !model.hasReceivedAnySync && model.directProfile != nil && model.activeChannel == .direct {
            return WaiWatchInk.running
        }
        if model.inbox.pendingCount > 0 { return WaiWatchInk.waiting }
        if !model.activeRunningItems.isEmpty || isDirectNegotiating { return WaiWatchInk.running }
        return model.isIslandOnline ? WaiWatchInk.standby : WaiWatchInk.mute
    }

    private var idleMascotTint: Color {
        if model.isIslandOnline { return WaiWatchInk.standby }
        return isDirectNegotiating ? WaiWatchInk.running : WaiWatchInk.mute
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !model.hasReceivedAnySync && model.directProfile != nil && model.activeChannel == .direct {
                    WaiWatchSkeletonCard()
                } else if !model.inbox.orderedNeedsYou.isEmpty {
                    ForEach(Array(model.inbox.orderedNeedsYou.enumerated()), id: \.element.id) { idx, entry in
                        let badgeCount = (idx == 0 && model.inbox.pendingCount > 1) ? model.inbox.pendingCount : 0
                        switch entry {
                        case .approval(let approval):
                            WatchApprovalCard(
                                approval: approval,
                                pendingBadge: badgeCount,
                                isResolving: model.inbox.isResolvingApproval(approval.id),
                                onDecide: { model.decideApproval(approval, approve: $0) }
                            )
                        case .question(let question):
                            WatchQuestionCard(
                                item: question,
                                onSubmit: { model.submitUserInput(question, answers: $0) },
                                onDeferToMac: { model.deferQuestionToMac(question) },
                                onDeclineRestricted: { model.declineRestrictedQuestion(question) }
                            )
                        case .ticket(let ticket):
                            WatchStuckTicketCard(
                                ticket: ticket,
                                onEndTicket: { model.endTicket(ticketId: ticket.ticketId) }
                            )
                        case .wikiHeld(let held):
                            WatchWikiHeldCard(
                                item: held,
                                isResolving: model.inbox.isResolvingWikiHeld(held.id)
                            ) { approve in
                                model.decideWikiHeld(held, approve: approve)
                            }
                        case .external(let ext):
                            WatchExternalCard(item: ext)
                        }
                    }
                } else {
                    idleOrRunningHero
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 10)
        }
        .containerBackground(for: .navigation) {
            WaiWatchAmbientBackground(accent: ambientAccent)
        }
        .navigationTitle("WAI")
    }

    @ViewBuilder
    private var idleOrRunningHero: some View {
        if !model.activeRunningItems.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    WaiWatchPixelMascot(tint: WaiWatchInk.running, size: 13, motion: .running)
                    Text("正在进行（\(model.activeRunningItems.count)）")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(WaiWatchInk.running)
                }
                .padding(.horizontal, 3)

                ForEach(model.activeRunningItems, id: \.targetId) { item in
                    let isMain = item.targetId == model.mainTargetId
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.system(.footnote, design: .rounded).weight(.semibold))
                            .foregroundStyle(WaiWatchInk.primaryText)
                            .lineLimit(2)
                        Text(item.subtitle)
                            .font(.caption2)
                            .foregroundStyle(WaiWatchInk.secondaryText)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            if isMain {
                                WaiWatchActionPill(title: "主会话", tone: .softRun, compact: true) {
                                    onOpenMainChat()
                                }
                            }
                            WaiWatchActionPill(title: "停止", tone: .deny, compact: true) {
                                model.stopTurn(targetId: item.targetId)
                            }
                        }
                        .padding(.top, 1)
                    }
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))
                }
            }
        } else {
            VStack(spacing: 11) {
                Spacer(minLength: 10)
                WaiWatchPixelMascot(tint: idleMascotTint, size: 42)
                    .opacity(isDirectNegotiating && connectingPulse ? 0.55 : 1.0)
                    .scaleEffect(isDirectNegotiating && connectingPulse ? 0.94 : 1.0)
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                            connectingPulse = true
                        }
                    }

                VStack(spacing: 3) {
                    Text(
                        model.isIslandOnline
                            ? "一切安好"
                            : (isDirectNegotiating ? "正在连接 Mac" : "等待连接到 Mac")
                    )
                    .font(.system(.headline, design: .rounded).weight(.semibold))
                    .foregroundStyle(WaiWatchInk.primaryText)

                    Text(
                        model.isIslandOnline
                            ? "有事我会震动提醒你"
                            : (model.directProfile != nil ? "网络恢复后自动重连" : "在「连接」页完成引导后可独立直连")
                    )
                    .font(.caption2)
                    .foregroundStyle(WaiWatchInk.secondaryText)
                    .multilineTextAlignment(.center)
                }

                WaiWatchActionPill(
                    title: "语音对话",
                    systemImage: "mic.fill",
                    tone: .run
                ) {
                    onOpenMainChat()
                }
                .opacity((!model.isIslandOnline && model.mainTargetId == nil) ? 0.45 : 1)
                .disabled(!model.isIslandOnline && model.mainTargetId == nil)
                .padding(.top, 6)
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 表端待决卡片（去外框套娃 + 横排双胶囊）

private struct WatchApprovalCard: View {
    let approval: BridgeApprovalDTO
    let pendingBadge: Int
    let isResolving: Bool
    let onDecide: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                WaiWatchPixelMascot(tint: WaiWatchInk.waiting, size: 12)
                Text(approval.sourceName)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(WaiWatchInk.waiting)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if pendingBadge > 1 {
                    Text("\(pendingBadge)")
                        .font(.system(.caption2, design: .monospaced).weight(.bold))
                        .foregroundStyle(WaiWatchInk.onAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(WaiWatchInk.waiting))
                }
            }

            if let email = approval.emailPreview {
                Text(email.subject.isEmpty ? "发送邮件确认" : email.subject)
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .foregroundStyle(WaiWatchInk.primaryText)
                    .lineLimit(2)
                VStack(alignment: .leading, spacing: 3) {
                    Text("致：\(email.to.joined(separator: ", "))")
                        .font(.caption2)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                        .lineLimit(2)
                    if !email.bodyExcerpt.isEmpty {
                        Text(email.bodyExcerpt)
                            .font(.caption2)
                            .foregroundStyle(WaiWatchInk.tertiaryText)
                            .lineLimit(2)
                    }
                }
            } else {
                if let subject = approval.subject, !subject.isEmpty {
                    Text(subject)
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .foregroundStyle(WaiWatchInk.primaryText)
                        .lineLimit(2)
                }
                Text(approval.command)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(WaiWatchInk.primaryText)
                    .lineLimit(6)
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WaiWatchInk.surface))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(WaiWatchInk.waiting.opacity(0.24), lineWidth: 1)
                    )
            }

            if isResolving {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.75)
                    Text("等待 Mac 确认…")
                        .font(.caption2)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 7) {
                    WaiWatchActionPill(title: "拒绝", tone: .deny) { onDecide(false) }
                    WaiWatchActionPill(
                        title: approval.emailPreview != nil ? "发出" : "允许",
                        tone: .ok
                    ) { onDecide(true) }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 4)
    }
}

private struct WatchQuestionCard: View {
    let item: BridgeUserInputDTO
    let onSubmit: ([String: [String]]) -> Void
    let onDeferToMac: () -> Void
    let onDeclineRestricted: () -> Void

    @State private var page = 0
    @State private var answers: [String: String] = [:]
    @State private var confirmDecline = false

    private var currentIndex: Int {
        min(max(page, 0), max(0, item.questions.count - 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: item.restrictedOnMobile ? "lock.shield.fill" : "questionmark.bubble.fill")
                    .font(.caption2)
                    .foregroundStyle(WaiWatchInk.waiting)
                Text(item.restrictedOnMobile ? "本机凭证" : "等你回答")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(WaiWatchInk.waiting)
                Spacer(minLength: 0)
                if !item.restrictedOnMobile && item.questions.count > 1 {
                    Text("\(currentIndex + 1)/\(item.questions.count)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(WaiWatchInk.secondaryText)
                }
            }

            if item.restrictedOnMobile {
                if let q = item.questions.first {
                    Text(q.header.isEmpty ? q.question : q.header)
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .foregroundStyle(WaiWatchInk.primaryText)
                        .lineLimit(3)
                }
                Text("密码与令牌仅限 Mac 本机输入")
                    .font(.caption2)
                    .foregroundStyle(WaiWatchInk.secondaryText)

                HStack(spacing: 7) {
                    WaiWatchActionPill(title: "拒绝", tone: .deny) { confirmDecline = true }
                    WaiWatchActionPill(title: "回 Mac", tone: .run) { onDeferToMac() }
                }
                .padding(.top, 2)
            } else if item.questions.indices.contains(currentIndex) {
                let q = item.questions[currentIndex]
                Text(q.question)
                    .font(.system(.footnote, design: .rounded).weight(.medium))
                    .foregroundStyle(WaiWatchInk.primaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if !q.options.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(q.options, id: \.label) { opt in
                            let picked = answers[q.id] == opt.label
                            Button {
                                pick(question: q, value: opt.label)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                        .font(.caption)
                                        .foregroundStyle(picked ? WaiWatchInk.standby : WaiWatchInk.mute)
                                    Text(opt.label)
                                        .font(.caption)
                                        .foregroundStyle(WaiWatchInk.primaryText)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(picked ? WaiWatchInk.standby.opacity(0.18) : WaiWatchInk.card)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(
                                            picked ? WaiWatchInk.standby.opacity(0.52) : WaiWatchInk.hairline,
                                            lineWidth: 1
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                TextFieldLink(prompt: Text("语音或涂鸦回答…")) {
                    HStack(spacing: 5) {
                        Image(systemName: "mic.fill")
                            .font(.caption2.weight(.semibold))
                        Text("语音自定义回答")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(WaiWatchInk.softRunText)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(Capsule().fill(WaiWatchInk.softRunSurface))
                    .overlay(Capsule().strokeBorder(WaiWatchInk.softRunBorder, lineWidth: 1))
                } onSubmit: { spoken in
                    let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    pick(question: q, value: trimmed)
                }
                .buttonStyle(.plain)

                if item.questions.count > 1 && currentIndex > 0 {
                    Button("上一题") { page -= 1 }
                        .font(.caption2)
                        .buttonStyle(.plain)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                }
            }
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 4)
        .confirmationDialog("拒绝提供凭证？", isPresented: $confirmDecline, titleVisibility: .visible) {
            Button("拒绝提供", role: .destructive) { onDeclineRestricted() }
            Button("取消", role: .cancel) {}
        }
    }

    private func pick(question q: BridgeUserInputQuestion, value: String) {
        answers[q.id] = value
        if currentIndex + 1 < item.questions.count {
            page = currentIndex + 1
            return
        }
        let allDone = item.questions.allSatisfy { answers[$0.id]?.isEmpty == false }
        if allDone {
            let payload = Dictionary(uniqueKeysWithValues: item.questions.compactMap { q in
                answers[q.id].map { (q.id, [$0]) }
            })
            onSubmit(payload)
        }
    }
}

private struct WatchStuckTicketCard: View {
    let ticket: BridgeNeedsYouTicketDTO
    let onEndTicket: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Circle().fill(WaiWatchInk.waiting).frame(width: 6, height: 6)
                Text("工单「\(ticket.title)」")
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .foregroundStyle(WaiWatchInk.primaryText)
                    .lineLimit(2)
            }
            if !ticket.summary.isEmpty {
                Text(ticket.summary)
                    .font(.caption2)
                    .foregroundStyle(WaiWatchInk.secondaryText)
                    .lineLimit(3)
            }
            WaiWatchActionPill(title: "终止工单", tone: .deny, compact: true) {
                onEndTicket()
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))
    }
}

private struct WatchWikiHeldCard: View {
    let item: BridgeWikiHeldDTO
    let isResolving: Bool
    let onDecide: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("投稿「\(item.title)」")
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(WaiWatchInk.primaryText)
                .lineLimit(2)
            if isResolving {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.75)
                    Text("等待 Mac 处理…")
                        .font(.caption2)
                        .foregroundStyle(WaiWatchInk.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 7) {
                    WaiWatchActionPill(title: "不收", tone: .ghost, compact: true) { onDecide(false) }
                    WaiWatchActionPill(title: "收录", tone: .ok, compact: true) { onDecide(true) }
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))
    }
}

private struct WatchExternalCard: View {
    let item: BridgeExternalAgentDTO

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(item.agentName) · \(item.place)")
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(WaiWatchInk.primaryText)
                .lineLimit(1)
            Text(item.waitingFor ?? "需回 Mac 处理")
                .font(.caption2)
                .foregroundStyle(WaiWatchInk.secondaryText)
                .lineLimit(2)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiWatchInk.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiWatchInk.hairline))
    }
}
