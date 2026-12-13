import SwiftUI

/// `/resume` 的岛内会话选择器：浮在 composer 上方，列出历史会话（岛内、最后对话最近在前），
/// 点一行即 `thread/resume` 恢复到岛里——不再跳转到设置。与「/」面板、问答卡片同一套叠层位。
struct SessionPickerView: View {
    @ObservedObject var vm: SurfaceState
    @State private var hovered: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.8))
                Text("恢复会话")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                Spacer(minLength: 0)
                Button { vm.closeSessionPicker() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.55)).padding(4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)

            content
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: Layout.overlayHeight - 8, alignment: .top)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.10)))
    }

    @ViewBuilder private var content: some View {
        if vm.sessionsLoading {
            SkeletonRows(count: 4, leading: .dot, rowHeight: 40, horizontalPadding: 10)
                .padding(.horizontal, 4)
        } else if vm.sessions.isEmpty {
            centeredHint("没有可恢复的岛内会话")
        } else {
            // 翻页:每页 4 条正好放满叠层,点选目标不随滚动漂移。
            PagedList(data: vm.sessions, perPage: 4, spacing: 2) { session in
                row(session)
                    .contentShape(Rectangle())
                    .onTapGesture { vm.resumeSession(session) }
                    .onHover { hovered = $0 ? session.id : (hovered == session.id ? nil : hovered) }
            }
            .padding(.horizontal, 4)
        }
    }

    private func row(_ s: SessionSummary) -> some View {
        HStack(spacing: 8) {
            // 未读蓝点:该会话在你没看着的时候有了新活动(后台完成/待确认)。
            // 占位恒定(opacity 显隐),行布局不因已读未读变化。
            Circle()
                .fill(Color.blue)
                .frame(width: 6, height: 6)
                .opacity(isUnread(s) ? 1 : 0)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.title.isEmpty ? "（无标题会话）" : s.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92)).lineLimit(1)
                Text(s.subtitle)
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(hovered == s.id ? 0.10 : 0),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 正被看着的前台会话永远算已读（它的 rollout 在长回答期间持续更新,别对自己亮点）。
    private func isUnread(_ s: SessionSummary) -> Bool {
        guard vm.selectedChat.threadID != s.id else { return false }
        return SessionReadMarks.isUnread(id: s.id, lastActivity: s.lastActivityAt)
    }

    private func centeredHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 18)
    }
}
