/// 输入区上方当前占据会话区域的本地覆盖层。
/// Slash 面板与会话选择器互斥，因此使用单一枚举保证二者切换是一次原子状态变更。
enum ComposerOverlay: Equatable {
    case none
    case slash
    case sessionPicker

    /// 当前是否需要为覆盖层预留固定高度。
    var isPresented: Bool { self != .none }
}
