import AppKit
import SwiftUI

/// Offscreen snapshotting for headless visual checks. Triggered by setting the
/// `WAI_RENDER_DIR` environment variable; writes PNGs of each island state and exits.
/// Not part of the shipping path — purely a dev aid.
enum PreviewRenderer {
    @MainActor
    static func renderAll(toDirectory path: String) {
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Collapsed pill.
        let collapsed = IslandViewModel()
        collapsed.mode = .collapsed
        render(IslandRootView(vm: collapsed),
               size: CGSize(width: Layout.leftWing + 221 + Layout.rightWing, height: Layout.collapsedHeight),
               to: dir.appendingPathComponent("01-collapsed.png"))

        // Expanded composer (empty input → placeholder shows).
        let composer = IslandViewModel()
        composer.mode = .expanded
        render(IslandRootView(vm: composer),
               size: CGSize(width: Layout.expandedWidth, height: Layout.composerHeight),
               to: dir.appendingPathComponent("02-composer.png"))

        // Answering state with sample streamed text.
        let answering = IslandViewModel()
        answering.mode = .expanded
        answering.messages = [
            ChatMessage(role: .user, text: "帮我整理今天的下载文件夹"),
            ChatMessage(role: .assistant, text: "好的，我来看看下载文件夹里今天的文件。"),
        ]
        render(IslandRootView(vm: answering),
               size: CGSize(width: Layout.expandedWidth, height: Layout.answeringHeight),
               to: dir.appendingPathComponent("03-answering.png"))

        FileHandle.standardError.write("rendered previews → \(path)\n".data(using: .utf8)!)
    }

    @MainActor
    private static func render<V: View>(_ view: V, size: CGSize, to url: URL) {
        // Composite over a wallpaper-ish backdrop so the dark glass is visible.
        let scene = ZStack {
            LinearGradient(
                colors: [Color(red: 0.20, green: 0.30, blue: 0.24),
                         Color(red: 0.09, green: 0.14, blue: 0.12)],
                startPoint: .top, endPoint: .bottom
            )
            view.frame(width: size.width, height: size.height)
        }
        .frame(width: size.width + 60, height: size.height + 60)

        let renderer = ImageRenderer(content: scene)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
