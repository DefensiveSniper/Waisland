import AppKit
import Foundation
import WebKit

/// 空间工具里要岛执行的那一个:space_inspect。定义与审批档在内核(island_specs/spaces.json),
/// 建、列、改、删内核直接读写 `~/.wai/spaces`,这里只管渲染。
@MainActor
enum SpaceTools {
    static func call(_ name: String, _ args: [String: Any]) async -> EventKitService.Outcome? {
        guard name == "space_inspect" else { return nil }
        let id = (args["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard SpaceLibrary.isValidID(id) else { return .fail("空间编号不对:\(id)") }
        let folder = SpaceLibrary.root.appendingPathComponent(id, isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.html").path) else {
            return .fail("空间 \(id) 没有 index.html。")
        }
        return .done(await inspect(id, folder: folder))
    }

    /// 在离屏网页里载入这个空间,等载完(最多 5 秒)再等一会儿让脚本与 wai.fetch 跑完,
    /// 回截图路径、页面报错、console.error 与 wai.fetch 失败。
    static func inspect(_ id: String, folder: URL) async -> String {
        let size = NSRect(x: 0, y: 0, width: 1100, height: 760)
        let window = NSWindow(contentRect: size.offsetBy(dx: -20_000, dy: -20_000), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let web = SpaceWebView(spaceID: id, folder: folder) { _ in }
        web.frame = size
        window.contentView = NSView(frame: size)
        window.contentView?.addSubview(web)
        web.loadEntry()
        defer { web.teardown(); window.contentView = nil }

        let start = Date()
        while !web.finishedLoading, Date().timeIntervalSince(start) < 5 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)

        var lines: [String] = []
        if let shot = await snapshot(web, id: id) {
            lines.append("截图:\(shot.path)(用 view_image 看)")
        } else {
            lines.append("截图没拍成。")
        }
        if !web.finishedLoading { lines.append("5 秒内没载完。") }
        lines.append(section("页面报错", web.pageErrors))
        lines.append(section("console.error", web.consoleErrors))
        lines.append(section("wai.fetch 失败", web.fetchFailures))
        return lines.joined(separator: "\n")
    }

    private static func section(_ title: String, _ items: [String]) -> String {
        items.isEmpty ? "\(title):没有" : "\(title):\n" + items.map { "- " + $0 }.joined(separator: "\n")
    }

    private static func snapshot(_ web: WKWebView, id: String) async -> URL? {
        guard let image = try? await web.takeSnapshot(configuration: nil),
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wai-space-inspect", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(id)-\(Int(Date().timeIntervalSince1970)).png")
        return (try? png.write(to: file)) != nil ? file : nil
    }
}
