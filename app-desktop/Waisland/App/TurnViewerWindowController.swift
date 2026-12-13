import AppKit

extension Notification.Name {
    /// 查看窗显示前发出(object 是发出它的查看窗控制器)，使灵动岛先走自身的标准收缩流程。
    static let turnViewerWillShow = Notification.Name("wai.turnViewerWillShow")
    /// 查看窗关闭前发出；岛要跟着展开时回填展开态目标 frame，不回填则查看窗直接关掉。
    static let turnViewerWillClose = Notification.Name("wai.turnViewerWillClose")
}

/// 关闭转场的同步请求对象；岛窗口在通知回调中写入展开态目标 frame。
@MainActor
final class TurnViewerIslandExpansionRequest {
    /// 正在关闭的那扇查看窗，与 `turnViewerWillShow` 的 object 是同一个控制器
    let viewer: ObjectIdentifier
    var targetFrame: NSRect?

    init(viewer: ObjectIdentifier) {
        self.viewer = viewer
    }
}

/// 管理可复用的纯 AppKit 单轮查看窗口；窗口内容每次只接收一个 `TranscriptTurn`。
@MainActor
final class TurnViewerWindowController: ViewerWindowController {
    static let shared = TurnViewerWindowController()

    private var contentController: TurnViewerViewController?

    private init() {
        super.init(contentSize: NSSize(width: 760, height: 640),
                   minimumSize: NSSize(width: 560, height: 420))
    }

    func show(turn: TranscriptTurn) {
        show(title: "本轮对话",
             refresh: { contentController?.viewerView.configure(turn: turn) },
             makeContent: {
                 let controller = TurnViewerViewController(turn: turn)
                 contentController = controller
                 return controller
             })
    }
}
