import AppKit
import SwiftUI

extension SnapshotRenderer {
    /// 空间页:`spaces` 列表与选中的空间;`spaces-error` 页面报错条;`spaces-menu` 细栏「…」菜单开着;
    /// `spaces-empty` 一个空间都没有。空间写进临时目录,不读用户的 ~/.wai/spaces。网页本身离屏画不出来,只看外框。
    @MainActor
    static func snapshotSpaces(dir: URL) {
        let shots = ["spaces", "spaces-error", "spaces-menu", "spaces-empty"].filter(wanted)
        guard !shots.isEmpty else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wai-spaces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in shots {
            let spacesRoot = root.appendingPathComponent(name)
            if name != "spaces-empty" { writeSpacesFixture(root: spacesRoot) }
            let center = SessionCenter(botCluster: BotCluster(directory: root.appendingPathComponent("tickets-\(name)")))
            let navigation = DesktopNavigation()
            navigation.page = .spaces
            let model = navigation.spaces
            model.root = spacesRoot
            model.refreshNow()
            model.select("news-board")
            switch name {
            case "spaces-error":
                model.reportError("news-board", "TypeError: undefined is not an object (evaluating 'data.items.map')\n    at render (index.html:42)")
            case "spaces-menu":
                DeskMenuLayer.drawsInline = true
                // 顶栏「…」:右边距 20、面板开关 30、间距 10
                let right = MainWindow.defaultContentSize.width - 60
                navigation.rowMenu = DeskMenuRequest(id: "space-bar-news-board",
                                                     anchor: CGRect(x: right - 30, y: 11, width: 30, height: 30),
                                                     items: [
                                                         DeskMenuItem(title: "重新载入", icon: "arrow.clockwise") {},
                                                         DeskMenuItem(title: "在 Finder 中显示", icon: "folder") {},
                                                         DeskMenuItem(title: "删除", icon: "trash", destructive: true,
                                                                      separatorBefore: true) {},
                                                     ])
            default:
                break
            }
            let view = DesktopRootView(surface: SurfaceState(center: center), navigation: navigation) { _ in }
                .environmentObject(DesktopServices())
            captureMainWindow(view, size: MainWindow.defaultContentSize, dir: dir, name: name)
            DeskMenuLayer.drawsInline = false
        }
    }

    static func writeSpacesFixture(root: URL) {
        func space(_ id: String, _ name: String, icon: String, description: String, hoursAgo: Double,
                   svg: String? = nil) {
            let folder = root.appendingPathComponent(id)
            if let svg {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? svg.write(to: folder.appendingPathComponent("icon.svg"), atomically: true, encoding: .utf8)
            }
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("data"),
                                                     withIntermediateDirectories: true)
            let meta: [String: Any] = ["name": name, "icon": icon, "description": description]
            if let data = try? JSONSerialization.data(withJSONObject: meta) {
                try? data.write(to: folder.appendingPathComponent("space.json"))
            }
            let page = folder.appendingPathComponent("index.html")
            try? "<!doctype html><title>\(name)</title>".write(to: page, atomically: true, encoding: .utf8)
            let date = Date().addingTimeInterval(-hoursAgo * 3600)
            for url in [folder, folder.appendingPathComponent("space.json"), page, folder.appendingPathComponent("data")] {
                try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            }
        }
        space("news-board", "科技新闻", icon: "newspaper", description: "每天早上汇总的科技新闻", hoursAgo: 2, svg: """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 45 45"><rect width="45" height="45" rx="11" fill="#1E2A3A"/>\
            <rect x="9.5" y="11" width="21" height="24" rx="3" fill="#F2F4F7"/><rect x="13" y="15" width="10" height="2.6" rx="1.3" fill="#1E2A3A"/>\
            <rect x="13" y="20.5" width="14" height="1.8" rx="0.9" fill="#8A97A8"/><rect x="13" y="24.5" width="14" height="1.8" rx="0.9" fill="#8A97A8"/>\
            <path d="M33.5 8.5l1.7 4.1 4.1 1.7-4.1 1.7-1.7 4.1-1.7-4.1-4.1-1.7 4.1-1.7z" fill="#FFA300"/></svg>
            """)
        space("player", "我的播放器", icon: "music.note", description: "本机音乐和歌单", hoursAgo: 26, svg: """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 45 45"><rect width="45" height="45" rx="11" fill="#3A1F33"/>\
            <circle cx="22.5" cy="22.5" r="13" fill="#E8577E"/><circle cx="22.5" cy="22.5" r="4" fill="#3A1F33"/></svg>
            """)
        space("paper-progress", "论文进度", icon: "chart.dots.scatter", description: "三篇稿子的状态看板", hoursAgo: 80)
    }
}
