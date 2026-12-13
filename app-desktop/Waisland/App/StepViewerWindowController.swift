import AppKit

/// 单个步骤的纯 AppKit 详情窗。与「本轮对话」窗共用开合编排，各自独立窗口。
@MainActor
final class StepViewerWindowController: ViewerWindowController {
    static let shared = StepViewerWindowController()

    private var contentController: StepViewerViewController?

    private init() {
        super.init(contentSize: NSSize(width: 720, height: 600),
                   minimumSize: NSSize(width: 520, height: 380))
    }

    func show(step: AgentStep) {
        show(title: step.title,
             refresh: { contentController?.viewerView.configure(step: step) },
             makeContent: {
                 let controller = StepViewerViewController(step: step)
                 contentController = controller
                 return controller
             })
    }
}
