import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 一轮里连着 6 张凭证取用回执叠成一摞(`desktop-receipt-deck*`):
    /// 收起、收起时悬停、开合到一半、展开、展开后悬停第二张,各一张。
    @MainActor
    static func snapshotReceiptDeck(dir: URL) {
        let shots = ["desktop-receipt-deck", "desktop-receipt-deck-hover", "desktop-receipt-deck-mid",
                     "desktop-receipt-deck-open", "desktop-receipt-deck-open-hover"].filter(wanted)
        guard !shots.isEmpty else { return }
        defer {
            ReceiptDeckMotion.forcedProgress = nil
            ReceiptDeckMotion.forcedHover = false
            SegmentedReplyView.forceExpandForSnapshot = false
        }
        for name in shots {
            ReceiptDeckMotion.forcedProgress = name == "desktop-receipt-deck-mid" ? 0.5 : nil
            ReceiptDeckMotion.forcedHover = name.hasSuffix("-hover")
            SegmentedReplyView.forceExpandForSnapshot = name.contains("-open")
            let ticketsDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("wai-receipt-deck-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: ticketsDir) }
            let center = SessionCenter(botCluster: BotCluster(directory: ticketsDir))
            center.mainChat.messages = [ChatMessage(role: .user, text: "测一下 web-1 上 gemini 3.8 能不能用"),
                                        receiptDeckReply()]
            let root = DesktopRootView(surface: SurfaceState(center: center), navigation: DesktopNavigation()) { _ in }
                .environmentObject(DesktopServices())
            captureMainWindow(root, size: NSSize(width: 1280, height: 1100), dir: dir, name: name)
        }
    }

    /// 两段正文之间连着 6 次取用同一条凭证(Key 够长,露头尾)
    @MainActor
    static func receiptDeckReply(tailParagraphs: Int = 0) -> ChatMessage {
        let start = Date().addingTimeInterval(-15 * 60)
        let purposes = ["对比测试 web-1 CPA 上几个 gemini 模型是否可用", "测试 web-1 CPA 上 gemini 模型可用性",
                        "诊断 gemini-3.8-flash-high 503", "诊断 gemini-3.8-flash-high 返回",
                        "在 web-1 本机测试 3.8-flash-high", "测试 gateway.example.com 上的 gemini-3.8-flash-high"]
        let receipts = purposes.enumerated().map { i, purpose in
            CardReceipt(id: UUID(), body: .credential(.init(
                kind: .request, name: "CPA 网关 (web-1)", purpose: purpose,
                items: [.init(label: "Key", value: CardReceipt.keyMask("sk-AbCdEfGhIjKlMnOp9xQz"), monospaced: true)],
                accepted: true)), at: start.addingTimeInterval(Double(i) * 50), segment: 1)
        }
        let paragraph = "gemini-3.8-flash-high 在两个网关上都返回 503，上游模型暂时不可用，不是 CPA 的配置问题。"
        let tail = ([paragraph] + (0..<tailParagraphs).map { "- 第 \($0 + 1) 条:" + paragraph }).joined(separator: "\n\n")
        let segments = ["基础指标正常，我再看一眼近期日志报错和对外可用性（节点连通 + CPA 接口）。", tail]
        let reply = ChatMessage(role: .assistant, text: segments.joined(separator: "\n\n"),
                                sealedSegments: segments, segmentStepMarks: [0, 0])
        reply.receipts = receipts
        return reply
    }
}
