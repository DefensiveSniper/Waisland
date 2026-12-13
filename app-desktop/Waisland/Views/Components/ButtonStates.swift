import SwiftUI

/// 按钮此刻的交互状态,交给按钮自己画。
struct ButtonPhase: Equatable {
    /// 鼠标在按钮上;停用时恒为 false
    var hovering = false
    /// 正按住;停用时恒为 false
    var pressed = false
    var enabled = true
}

/// 按钮按下与停用的统一画法。各按钮静止、悬停的底色照旧,按下在悬停之上再深一级。
enum ButtonInk {
    /// 半透明底按下时比悬停再加的不透明度
    static let pressStep: Double = 0.06
    /// 实色底悬停时盖的一层白
    static let solidHover = Color.white.opacity(0.14)
    /// 实色底按下时盖的一层黑
    static let solidPress = Color.black.opacity(0.12)
    /// 只有图标或文字、没有底色的按钮:按下时字形不透明度乘上这个
    static let pressGlyph: Double = 0.75
    /// 没画自己停用态的按钮,停用时整体的不透明度(与系统 .plain 停用实测一致)
    static let disabledOpacity: Double = 0.5
    /// 按下、松开的过渡
    static let press = Animation.easeOut(duration: 0.08)

    /// 半透明底的三级:静止、悬停、按下(悬停再加 `pressStep`)
    static func fill(rest: Double, hover: Double, _ phase: ButtonPhase) -> Double {
        phase.pressed ? hover + pressStep : phase.hovering ? hover : rest
    }

    /// 字形的三级:静止、悬停、按下(悬停乘 `pressGlyph`)
    static func glyph(rest: Double, hover: Double, _ phase: ButtonPhase) -> Double {
        phase.pressed ? hover * pressGlyph : phase.hovering ? hover : rest
    }

    /// 实色底上盖的那层:悬停提亮、按下压暗
    static func solidOverlay(_ phase: ButtonPhase) -> Color {
        phase.pressed ? solidPress : phase.hovering ? solidHover : .clear
    }
}

/// 自己画状态的按钮样式。系统 `.plain` 会在按下时把内容压暗、停用时再压一层,
/// 和按钮自己画的状态叠在一起;换成这个样式,看到的就只有按钮自己的画法。
///
/// `face` 拿到按钮内容和此刻的状态,返回画好的样子。按钮没画停用态时,停用后整体
/// 压到 `ButtonInk.disabledOpacity`;自己画了停用态的传 `ownsDisabled: true`。
struct PhaseButtonStyle<Face: View>: ButtonStyle {
    var ownsDisabled = false
    let face: (ButtonStyleConfiguration.Label, ButtonPhase) -> Face

    init(ownsDisabled: Bool = false,
         @ViewBuilder face: @escaping (ButtonStyleConfiguration.Label, ButtonPhase) -> Face) {
        self.ownsDisabled = ownsDisabled
        self.face = face
    }

    func makeBody(configuration: Configuration) -> some View {
        PhaseButtonFace(configuration: configuration, ownsDisabled: ownsDisabled, face: face)
    }
}

private struct PhaseButtonFace<Face: View>: View {
    let configuration: ButtonStyleConfiguration
    let ownsDisabled: Bool
    let face: (ButtonStyleConfiguration.Label, ButtonPhase) -> Face
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        let phase = ButtonPhase(hovering: hovering && enabled,
                                pressed: configuration.isPressed && enabled,
                                enabled: enabled)
        face(configuration.label, phase)
            .opacity(enabled || ownsDisabled ? 1 : ButtonInk.disabledOpacity)
            .onHover { hovering = $0 }
            .animation(ButtonInk.press, value: phase.pressed)
    }
}
