import SwiftUI

/// 自绘开关:36×20 的轨道、16 的白色滑钮。打开时轨道用强调色,滑钮带一点过冲滑过去;
/// 按住时滑钮朝轨道中间伸长。
struct WaiSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(PhaseButtonStyle { [isOn = configuration.isOn] _, phase in
                WaiSwitchFace(isOn: isOn, phase: phase)
            })
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

private struct WaiSwitchFace: View {
    let isOn: Bool
    let phase: ButtonPhase

    private static let size = CGSize(width: 36, height: 20)
    private static let knob: CGFloat = 16
    private static let inset: CGFloat = 2

    var body: some View {
        Capsule()
            .fill(isOn ? Color.accentColor : Color.white.opacity(ButtonInk.fill(rest: 0.13, hover: 0.19, phase)))
            .overlay(Capsule().fill(isOn ? ButtonInk.solidOverlay(phase) : .clear))
            .frame(width: Self.size.width, height: Self.size.height)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(.white)
                    .frame(width: Self.knob + (phase.pressed ? 4 : 0), height: Self.knob)
                    .padding(.horizontal, Self.inset)
            }
            .contentShape(Capsule())
            // 没有字,自报一条基线:放进按文字基线对齐的设置行里与字居中
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: isOn)
            .animation(.easeOut(duration: 0.12), value: phase)
    }
}
