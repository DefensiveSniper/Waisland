import SwiftUI

/// 会话里某一步的详情弹窗：复用纯 AppKit `StepViewerNSView`，× / Esc / 点背景关闭。
struct DesktopStepDetailOverlay: View {
    @ObservedObject var navigation: DesktopNavigation

    static let size = CGSize(width: 760, height: 600)

    var body: some View {
        ZStack {
            if let step = navigation.stepDetail {
                ModalBackdrop { close() }
                    .transition(.opacity)
                GeometryReader { geo in
                    StepViewerRepresentable(step: step, onClose: close)
                        .frame(width: max(0, min(Self.size.width, geo.size.width - 32)),
                               height: max(0, min(Self.size.height, geo.size.height - 32)))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08)))
                        .shadow(color: .black.opacity(0.55), radius: 40, y: 15)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityLabel("步骤详情")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(SettingsEscapeCatcher { close() })
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: navigation.stepDetail?.id)
    }

    private func close() {
        navigation.stepDetail = nil
    }
}

private struct StepViewerRepresentable: NSViewRepresentable {
    let step: AgentStep
    let onClose: () -> Void

    func makeNSView(context: Context) -> StepViewerNSView {
        StepViewerNSView(step: step, onClose: onClose)
    }

    func updateNSView(_ nsView: StepViewerNSView, context: Context) {
        nsView.configure(step: step, onClose: onClose)
    }
}
