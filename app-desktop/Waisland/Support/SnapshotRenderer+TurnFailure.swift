import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 报错卡(`desktop-turn-error`):一轮刚开始就报错(网关没账号,原文整段)与写了一半断流两种;
    /// `desktop-turn-error-retrying`:点了重试、正在撤回失败那一轮。
    @MainActor
    static func snapshotTurnFailure(dir: URL) {
        let shots = ["desktop-turn-error", "desktop-turn-error-retrying"].filter(wanted)
        guard !shots.isEmpty else { return }
        for name in shots {
            let ticketsDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("wai-turn-error-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: ticketsDir) }
            let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
            let first = ChatMessage(role: .assistant, text: "", feedbackIntent: "")
            first.turnError = TurnFailure(model: "gemini-4-hydrogen-xhigh", raw: """
                unexpected status 503 Service Unavailable: auth_unavailable: no auth available (providers=antigravity, model=gemini-4-hydrogen-xhigh; last upstream error: {
                  "error": {
                    "code": 503,
                    "message": "No capacity available for model gemini-4-hydrogen-xhigh on the server",
                    "status": "UNAVAILABLE",
                    "details": [
                      {
                        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                        "reason": ...), url: https://gateway.example.com/v1/responses, cf-ray: 0000000000000000-XXX
                """, canRetry: false)
            let second = ChatMessage(role: .assistant,
                                     text: "web-1 是 203.0.113.10（云服务器），我先看负载和磁盘，再看最近的服务日志。",
                                     feedbackIntent: "")
            second.turnError = TurnFailure(model: "gpt-5.5",
                                           raw: "stream disconnected before completion: stream closed before response.completed",
                                           canRetry: true, retrying: name.hasSuffix("-retrying"))
            center.mainChat.messages = [
                ChatMessage(role: .user, text: "去 github 上搜索一个叫做 t3-code 的高星 repo，整理一下功能"), first,
                ChatMessage(role: .user, text: "检查一下 web-1 的服务器状况"), second,
            ]
            let root = DesktopRootView(surface: SurfaceState(center: center), navigation: DesktopNavigation()) { _ in }
                .environmentObject(DesktopServices())
            captureMainWindow(root, size: MainWindow.defaultContentSize, dir: dir, name: name)
        }
    }
}
