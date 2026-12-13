import Foundation

/// 一轮报错后挂在那条回复上的报错卡:哪个模型、内核给的报错原文、能不能重试。
/// 模型和网关的问题不分类,都写「<模型> 目前无法使用」,原文原样展开。
struct TurnFailure: Equatable {
    /// 这一轮用的模型(会话姿态里的)
    let model: String
    /// 内核给的报错原文;同一轮连来几条不同的,空行接在一起
    var raw: String
    /// 主会话与侧聊里、且是这条会话最后一轮时才能重试;之后又跑了一轮就收掉按钮
    var canRetry: Bool
    /// 点了重试、正在撤回失败的这一轮
    var retrying = false

    var title: String { (model.isEmpty ? "模型" : model) + " 目前无法使用" }
}

/// 重跑这一轮要用的东西:原样再发一次,结果写回同一条回复。
struct TurnRetryInput {
    let userBubble: String
    let agentInput: [AgentInputItem]
    let imagePaths: [String]
    let filePaths: [String]
    let islandNotice: Bool
}
