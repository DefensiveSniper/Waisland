import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 内置浏览器的网页「回复」:选中文字后的「回复」按钮、点选元素后的虚线框与按钮、展开后的像素气泡。
    /// 离屏不起 Chromium,底下用一块仿网页的深色底与几行字代替。产物名以 `page-reply-` 开头。
    @MainActor
    static func snapshotPageReply(dir: URL) {
        let names = ["page-reply-text-pill", "page-reply-text-bubble", "page-reply-element-bubble",
                     "page-reply-text-pill-below", "page-reply-text-bubble-above",
                     "page-reply-light-pill", "page-reply-light-bubble", "page-reply-element-pill", "page-reply-region-pill"]
        guard names.contains(where: wanted) else { return }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-page-reply-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let center = SessionCenter(botCluster: BotCluster(directory: scratch.appendingPathComponent("workers")))
        let surface = SurfaceState(center: center)
        let size = CGSize(width: 440, height: 420)
        // 选区第二行那一段、页头的按钮
        let textAnchor = PageReply.Anchor(target: .text("因为每一步都得自己回头检查"),
                                          first: CGRect(x: 182, y: 118, width: 200, height: 20),
                                          last: CGRect(x: 16, y: 140, width: 96, height: 20))
        let button = PageReplyWatcher.Element(backendNodeId: 0, label: "按钮「Try Claude Code」", text: "")
        let elementAnchor = PageReply.Anchor(target: .element(button),
                                             first: CGRect(x: 250, y: 20, width: 168, height: 34),
                                             last: CGRect(x: 250, y: 20, width: 168, height: 34))
        // 贴着可视区顶的选区(「回复」翻到下方)、贴着底的选区(气泡翻到上方、尾巴朝下)
        let topAnchor = PageReply.Anchor(target: .text("团队怎样让代理验证自己的工作"),
                                         first: CGRect(x: 16, y: 6, width: 260, height: 26),
                                         last: CGRect(x: 16, y: 6, width: 260, height: 26))
        let bottomAnchor = PageReply.Anchor(target: .text("再把结论交给你"),
                                            first: CGRect(x: 120, y: 360, width: 110, height: 20),
                                            last: CGRect(x: 120, y: 360, width: 110, height: 20))
        let area = CGRect(x: 12, y: 72, width: 412, height: 116)
        let region = PageReply.Anchor(target: .region(label: "框选区域", text: "", image: scratch.appendingPathComponent("area.png")),
                                      first: area, last: area)
        let draft = "这里说的验证循环,和我们现在的测试流程比差在哪?"
        let cases: [(String, PageReply.Anchor, Bool, String, Bool)] = [
            (names[0], textAnchor, false, "", false),
            (names[1], textAnchor, true, draft, false),
            (names[2], elementAnchor, true, "", false),
            (names[3], topAnchor, false, "", false),
            (names[4], bottomAnchor, true, draft, false),
            (names[5], textAnchor, false, "", true),
            (names[6], textAnchor, true, draft, true),
            (names[7], elementAnchor, false, "", false),
            (names[8], region, false, "", true),
        ]
        for (name, anchor, composing, draft, light) in cases where wanted(name) {
            let reply = PageReply(cdp: CDPChannel())
            reply.stage(anchor, composing: composing, draft: draft)
            let container = FlippedNSView(frame: NSRect(origin: .zero, size: size))
            let bgHost = NSHostingView(rootView: fakePage(light: light, showSelection: anchor.boxRect == nil).frame(width: size.width, height: size.height))
            bgHost.frame = container.bounds
            container.addSubview(bgHost)
            let overlay = PageReplyOverlayNSView(reply: reply, source: { "" }, surface: surface)
            overlay.frame = container.bounds
            container.addSubview(overlay)
            let window = NSWindow(contentRect: container.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = container
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            hideFromScreen(window)
            window.orderFrontRegardless()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            container.layoutSubtreeIfNeeded()
            if let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds) {
                container.cacheDisplay(in: container.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent(name + ".png"))
            }
            window.orderOut(nil)
        }
    }

    /// 仿网页:深色或白底、页头按钮、标题与一段正文,选区那一段铺上选中色
    private static func fakePage(light: Bool, showSelection: Bool) -> some View {
        let ink = light ? Color.black : Color.white
        let selection = light ? Color(red: 0.7, green: 0.84, blue: 1) : Color(red: 0.18, green: 0.36, blue: 0.56)
        return ZStack(alignment: .topLeading) {
            light ? Color.white : Color(red: 0x1d / 255, green: 0x1d / 255, blue: 0x1f / 255)
            Rectangle().fill(Color(red: 0.85, green: 0.47, blue: 0.36)).frame(width: 30, height: 20).offset(x: 16, y: 27)
            Text("Try Claude Code")
                .font(.system(size: 15)).foregroundStyle(.black)
                .frame(width: 168, height: 34).background(Color(white: 0.95)).offset(x: 250, y: 20)
            Text("团队怎样让代理验证自己的工作")
                .font(.system(size: 20, weight: .semibold)).foregroundStyle(ink.opacity(0.95))
                .offset(x: 16, y: 76)
            if showSelection {
                Rectangle().fill(selection).frame(width: 200, height: 20).offset(x: 182, y: 118)
                Rectangle().fill(selection).frame(width: 96, height: 20).offset(x: 16, y: 140)
            }
            Text("验证循环是把更多工作交出去的基础。没有它，你只能盯着一两个代理，因为每一步都得自己回头检查。有了可靠的证据，代理可以自己跑完测试、比对结果，再把结论交给你。")
                .font(.system(size: 14)).foregroundStyle(ink.opacity(0.82)).lineSpacing(6)
                .frame(width: 408, alignment: .leading).offset(x: 16, y: 118)
        }
    }
}
