import SwiftUI
import WaiMobileCore

/// 首页「等你处理」收件箱：顶部常驻「正在进行」状态条，按优先级呈现五类待决事项。
struct NeedsYouTabView: View {
    @Bindable var model: MobileBridgeModel
    let onOpenTarget: (String) -> Void
    let openPairing: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if !model.isPaired {
                    unpairedWelcomeCard
                } else {
                    if !model.activeRunningItems.isEmpty {
                        runningStatusStrip
                    }

                    if !model.hasReceivedInitialSnapshot {
                        VStack(spacing: 12) {
                            WaiSkeletonCard()
                            WaiSkeletonCard()
                        }
                        .waiShimmering()
                    } else if model.inbox.orderedNeedsYou.isEmpty {
                        allClearCard
                    } else {
                        ForEach(model.inbox.orderedNeedsYou) { entry in
                            switch entry {
                            case .approval(let approval):
                                ApprovalCardView(
                                    approval: approval,
                                    isResolving: model.inbox.isResolvingApproval(approval.id),
                                    onDecide: { model.decideApproval(approval, approve: $0) },
                                    onOpenTarget: { onOpenTarget($0) }
                                )
                            case .question(let question):
                                QuestionCardView(
                                    item: question,
                                    onSubmit: { model.submitUserInput(question, answers: $0) },
                                    onDeferToMac: { model.deferQuestionToMac(question) },
                                    onDeclineRestricted: { model.declineRestrictedQuestion(question) }
                                )
                            case .ticket(let ticket):
                                StuckTicketCardView(
                                    ticket: ticket,
                                    onOpen: { onOpenTarget(ticket.targetId) },
                                    onEndTicket: { model.endTicket(ticketId: ticket.ticketId) }
                                )
                            case .wikiHeld(let held):
                                WikiHeldCardView(
                                    item: held,
                                    isResolving: model.inbox.isResolvingWikiHeld(held.id)
                                ) { approve in
                                    model.decideWikiHeld(held, approve: approve)
                                }
                            case .external(let ext):
                                ExternalAgentCardView(item: ext)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(WaiMobileInk.window)
        .navigationTitle("等你处理")
        .toolbar {
            // 大标题位放自定义行，胶囊与标题同一行垂直居中；收起后的小标题仍取 navigationTitle
            ToolbarItem(placement: .largeTitle) {
                LargeTitleRow(title: "等你处理") {
                    ConnectionStatusPill(model: model, openPairing: openPairing)
                }
            }
        }
    }

    private var runningStatusStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(WaiMobileInk.running).frame(width: 7, height: 7)
                Text("正在进行（\(model.activeRunningItems.count)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WaiMobileInk.running)
            }
            ForEach(model.activeRunningItems, id: \.targetId) { item in
                Button {
                    if !item.targetId.hasPrefix("job:") {
                        onOpenTarget(item.targetId)
                    }
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(WaiMobileInk.primaryText)
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundStyle(WaiMobileInk.secondaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if item.targetId.hasPrefix("job:") {
                            Button("停止") { model.stopTurn(targetId: item.targetId) }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(WaiMobileInk.danger)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(WaiMobileInk.tertiaryText)
                        }
                    }
                    .padding(11)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WaiMobileInk.surface))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.running.opacity(0.28)))
    }

    private var unpairedWelcomeCard: some View {
        VStack(spacing: 14) {
            WaiPixelMascot(tint: WaiMobileInk.running, size: 44)
            Text("连接到你的 Mac WAI")
                .font(.headline)
                .foregroundStyle(WaiMobileInk.primaryText)
            Text("在 Mac 端打开「设置 ▸ 移动设备」点击开始配对，然后扫码即可远程审批、追流对话并引导 Apple Watch 直连。")
                .font(.footnote)
                .foregroundStyle(WaiMobileInk.secondaryText)
                .multilineTextAlignment(.center)
            Button {
                openPairing()
            } label: {
                Text("前往扫码配对")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(WaiMobileInk.running)
        }
        .padding(22)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WaiMobileInk.hairline))
        .padding(.top, 24)
    }

    private var allClearCard: some View {
        VStack(spacing: 10) {
            WaiPixelMascot(tint: WaiMobileInk.standby, size: 36)
            Text("暂无等你处理的事项")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WaiMobileInk.primaryText)
            Text(model.isIslandOnline ? "Mac 在线，有新审批、提问或受阻工单会立刻同步到这里。" : "当前 Mac 离线，恢复连接后将自动同步待决列表。")
                .font(.caption)
                .foregroundStyle(WaiMobileInk.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(WaiMobileInk.card))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(WaiMobileInk.hairline))
    }
}
