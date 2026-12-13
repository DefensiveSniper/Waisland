import SwiftUI

struct RootTabView: View {
    enum Tab: Hashable {
        case needsYou
        case sessions
        case settings
    }

    @Bindable var model: MobileBridgeModel
    @State private var selectedTab: Tab = .needsYou
    @State private var needsYouPath: [String] = []
    @State private var sessionsPath: [String] = []

    /// 独立管理各 tab 导航栈：切到「等你处理」或重复点当前 tab 时均回到根页。
    private var tabSelection: Binding<Tab> {
        Binding(
            get: { selectedTab },
            set: { next in
                if next == selectedTab {
                    switch next {
                    case .needsYou: needsYouPath.removeAll()
                    case .sessions: sessionsPath.removeAll()
                    case .settings: break
                    }
                } else {
                    selectedTab = next
                    if next == .needsYou {
                        needsYouPath.removeAll()
                    }
                }
            }
        )
    }

    var body: some View {
        TabView(selection: tabSelection) {
            NavigationStack(path: $needsYouPath) {
                NeedsYouTabView(model: model) { targetId in
                    needsYouPath = [targetId]
                } openPairing: {
                    selectedTab = .settings
                }
                .navigationDestination(for: String.self) { targetId in
                    ChatDetailView(model: model, targetId: targetId)
                }
            }
            .tabItem {
                Label("等你处理", systemImage: "tray.full.fill")
            }
            .badge(model.inbox.pendingCount)
            .tag(Tab.needsYou)

            NavigationStack(path: $sessionsPath) {
                SessionsTabView(model: model) { targetId in
                    sessionsPath = [targetId]
                }
                .navigationDestination(for: String.self) { targetId in
                    ChatDetailView(model: model, targetId: targetId)
                }
            }
            .tabItem {
                Label("会话与任务", systemImage: "bubble.left.and.bubble.right.fill")
            }
            .tag(Tab.sessions)

            NavigationStack {
                SettingsPairingView(model: model)
            }
            .tabItem {
                Label("设置", systemImage: "gearshape.fill")
            }
            .tag(Tab.settings)
        }
        .background(WaiMobileInk.window)
        .overlay(alignment: .top) {
            if let message = model.lastBannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(WaiMobileInk.waiting)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(WaiMobileInk.primaryText)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button {
                        model.dismissBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(WaiMobileInk.secondaryText)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(WaiMobileInk.card))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WaiMobileInk.waiting.opacity(0.45)))
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onChange(of: model.pendingNavigationTargetId) { _, targetId in
            guard let targetId else { return }
            selectedTab = .sessions
            sessionsPath = [targetId]
            model.pendingNavigationTargetId = nil
        }
        .onChange(of: model.pendingSelectNeedsYouTab) { _, shouldSelect in
            guard shouldSelect else { return }
            selectedTab = .needsYou
            needsYouPath.removeAll()
            model.pendingSelectNeedsYouTab = false
        }
    }
}
