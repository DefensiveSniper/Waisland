import SwiftUI

/// 首页最底部的派活栏:一句话交给主会话,由它开成工单。
struct DispatchBar: View {
    let router: HomeRouter

    @State private var text = ""
    @State private var sentNote = false
    @FocusState private var focused: Bool
    @ObservedObject private var themeStore = ThemeStore.shared

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let theme = themeStore.active
        let placeholder = (!theme.isDefault ? theme.copy.homeDispatchPlaceholder : nil)
            ?? "交给 WAI 一件事，它会开一张工单去做…"
        let fill = theme.isDefault ? Color.white.opacity(0.05) : theme.tokens.composerFill.swiftUIColor
        let border = theme.isDefault ? Color.white.opacity(0.12) : theme.tokens.composerBorder.swiftUIColor

        HStack(spacing: 10) {
            TextField("", text: $text, prompt: Text(placeholder)
                .foregroundColor(Color.white.opacity(0.5)))
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .foregroundStyle(DeskInk.primary)
                .focused($focused)
                .onSubmit(send)
                .frame(maxWidth: .infinity)
            if sentNote {
                Text("已交给主会话")
                    .font(.system(size: 12))
                    .foregroundStyle(HomeInk.runningText)
                    .transition(.opacity)
            }
            Button(action: send) {
                Text("派出去")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DeskInk.onAccent)
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(WaiInk.running.opacity(canSend ? 1 : 0.45),
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 50)
        .background(fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: theme.isDefault ? .clear : theme.tokens.composerGlow.swiftUIColor, radius: 14, y: 2)
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(border))
        .overlay(alignment: .top) {
            if !theme.isDefault {
                GeometryReader { geo in
                    ThemeSnowLedgeSwiftUIView(
                        slotID: .homeMarginsAndTimeline,
                        composerFrame: CGRect(x: 0, y: 18, width: geo.size.width, height: 50),
                        composerRightAvoidWidth: 44
                    )
                    .frame(width: geo.size.width, height: 28)
                    .offset(y: -18)
                    .allowsHitTesting(false)
                }
            }
        }
        .overlay {
            if !theme.isDefault {
                ThemeSlotSwiftUIView(slotID: .homeDispatchAndScanBar)
                    .allowsHitTesting(false)
            }
        }
    }

    private func send() {
        guard router.dispatch(text) else { return }
        text = ""
        withAnimation(.easeOut(duration: 0.2)) { sentNote = true }
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            withAnimation(.easeIn(duration: 0.2)) { sentNote = false }
        }
    }
}
