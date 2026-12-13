import SwiftUI

extension MemoryGraphCategory {
    /// 返回分类在星图中的编码色，颜色只承担分类辨识职责。
    var graphColor: Color {
        switch self {
        case .identity: return Color(red: 0.98, green: 0.72, blue: 0.34)
        case .preference: return Color(red: 0.77, green: 0.55, blue: 0.98)
        case .communication: return Color(red: 0.38, green: 0.78, blue: 0.95)
        case .context: return Color(red: 0.39, green: 0.58, blue: 0.96)
        case .tool: return Color(red: 0.38, green: 0.84, blue: 0.69)
        case .decision: return Color(red: 0.95, green: 0.50, blue: 0.45)
        case .person: return Color(red: 0.93, green: 0.62, blue: 0.80)
        case .other: return Color(red: 0.62, green: 0.65, blue: 0.70)
        }
    }

    /// 返回分类详情区使用的系统图标。
    var graphSymbol: String {
        switch self {
        case .identity: return "person.crop.circle"
        case .preference: return "heart"
        case .communication: return "text.bubble"
        case .context: return "scope"
        case .tool: return "wrench.and.screwdriver"
        case .decision: return "checkmark.seal"
        case .person: return "person.2"
        case .other: return "ellipsis"
        }
    }

    /// 返回分类在只读检查器中的简短解释。
    var graphDescription: String {
        switch self {
        case .identity: return "由用户明确表达并固结的身份信息。"
        case .preference: return "跨会话稳定出现的选择与倾向。"
        case .communication: return "你希望 WAI 如何表达和协作。"
        case .context: return "你正在推进的工作与持续上下文。"
        case .tool: return "你常用的工具、应用与工作方式。"
        case .decision: return "你拍板过、跨聊天都适用的取舍与原因。"
        case .person: return "你身边的人，以及他们和你的关系。"
        case .other: return "暂未归入固定画像分类的记忆。"
        }
    }
}
