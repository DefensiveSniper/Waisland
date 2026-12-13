import AppKit
import Quartz
import SwiftTerm
import SwiftUI
import WebKit

/// 文字视图自己决定右键菜单:`standard` 是按选区和剪贴板算好的剪切、复制、粘贴、全选
@MainActor
protocol TextMenuProviding: NSTextView {
    func menuItems(at point: NSPoint, standard: [DeskMenuItem]) -> [DeskMenuItem]
}

/// 原生 AppKit 视图自管右键菜单（替代透明 RightClickCatcher）。
@MainActor
protocol ContextMenuHandling: NSView {
    func handleContextMenu(at locationInWindow: NSPoint, window: NSWindow) -> Bool
}

/// 全应用的右键入口:按指针下的视图弹对应的自绘菜单,系统默认菜单不再出现。
/// 内置浏览器的页面例外,事件照常进 Chromium,由它报告点在什么上(见 `BrowserSession.showContextMenu`)。
@MainActor
enum ContextMenuRouter {
    /// 分发时做命中测试:`RightClickCatcher` 平时只认当前事件,这里还没轮到它
    fileprivate(set) static var resolving = false
    fileprivate static let regions = NSHashTable<ContextMenuRegion.RegionView>.weakObjects()
    private static var monitor: Any?
    /// 交给网页自己处理的那次右键按在哪(屏幕坐标)
    private static var pressPoint: NSPoint?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
            route(event) ? nil : event
        }
    }

    /// 返回 true 表示这次按下已经处理,不再往下发
    private static func route(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseDown,
           !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control) { return false }
        guard let window = event.window, !FloatingMenu.owns(window) else { return false }
        FloatingMenu.dismiss()
        pressPoint = nil
        var current = hitView(in: window, at: event.locationInWindow)
        while let view = current {
            if let handled = open(on: view, window: window, event: event) {
                if !handled { pressPoint = window.convertPoint(toScreen: event.locationInWindow) }
                return handled
            }
            current = view.superview
        }
        pressPoint = window.convertPoint(toScreen: event.locationInWindow)
        return false
    }

    /// 网页过一拍才报告点在什么上,菜单仍弹在按下右键的位置。取一次就清掉;不是右键引出的菜单用指针现在的位置。
    static func takePressPoint() -> NSPoint {
        defer { pressPoint = nil }
        return pressPoint ?? NSEvent.mouseLocation
    }

    private static func hitView(in window: NSWindow, at point: NSPoint) -> NSView? {
        guard let content = window.contentView else { return nil }
        resolving = true
        defer { resolving = false }
        return (content.superview ?? content).hitTest(point)
    }

    /// 这个视图有自己的菜单就弹出来;nil 表示继续看它的父视图
    private static func open(on view: NSView, window: NSWindow, event: NSEvent) -> Bool? {
        let location = event.locationInWindow
        switch view {
        case let handler as ContextMenuHandling:
            return handler.handleContextMenu(at: location, window: window) ? true : nil
        case let catcher as RightClickCatcher.RightClickView:
            catcher.onRightClick(catcher.convert(location, from: nil))
            return true
        case is SpaceWebView:
            // 空间页面不弹菜单:右键照常交给页面(页面可以自己接 contextmenu),系统菜单在 SpaceWebView 里清空
            return false
        case let web as WKWebView:
            showWebMenu(web, window: window, location: location)
            return true
        case is QLPreviewView:
            show(regionItems(in: window, at: location), window: window, location: location)
            return true
        case let term as TerminalView:
            showTerminalMenu(term, window: window, location: location)
            return true
        case let text as NSTextView:
            showTextMenu(text, window: window, location: location, keepSelection: true)
            return true
        case let field as NSTextField where field.isEditable || field.isSelectable:
            let wasEditing = field.currentEditor() != nil
            guard window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { return true }
            // 刚聚焦时系统全选了,右键粘贴不能把原来的字盖掉
            showTextMenu(editor, window: window, location: location, keepSelection: wasEditing)
            return true
        default:
            guard isTextInteraction(view) else { return nil }
            showInteractionMenu(view, window: window, location: location)
            return true
        }
    }

    private static func show(_ items: [DeskMenuItem], window: NSWindow, location: NSPoint) {
        let point = window.convertPoint(toScreen: location)
        FloatingMenu.present(items, anchor: NSRect(origin: point, size: .zero), host: window)
    }

    // MARK: 文字视图

    private static func showTextMenu(_ text: NSTextView, window: NSWindow, location: NSPoint, keepSelection: Bool) {
        if window.firstResponder !== text { window.makeFirstResponder(text) }
        let point = text.convert(location, from: nil)
        let index = text.characterIndexForInsertion(at: point)
        let selection = text.selectedRange()
        let inside = selection.length > 0 && index >= selection.location && index <= NSMaxRange(selection)
        // 输入法组字中不动光标,否则候选被打断
        if !(inside && keepSelection), !text.hasMarkedText() {
            text.setSelectedRange(NSRange(location: index, length: 0))
        }
        let standard = standardItems(for: text)
        let items = (text as? TextMenuProviding)?.menuItems(at: point, standard: standard) ?? standard
        show(items, window: window, location: location)
    }

    private static func showTerminalMenu(_ term: TerminalView, window: NSWindow, location: NSPoint) {
        if window.firstResponder !== term { window.makeFirstResponder(term) }
        let extras = regionItems(in: window, at: location)
        let hasSelection = term.getSelection()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        var items: [DeskMenuItem] = []
        if hasSelection {
            if let ask = extras.first(where: { $0.title == "问 WAI" }) {
                items.append(ask)
            }
            items.append(DeskMenuItem(title: "复制", icon: "doc.on.doc", separatorBefore: !items.isEmpty) {
                term.copy(term)
            })
        }
        if NSPasteboard.general.string(forType: .string)?.isEmpty == false {
            items.append(DeskMenuItem(title: "粘贴", icon: "doc.on.clipboard") {
                term.paste(term)
            })
        }
        items.append(DeskMenuItem(title: "全选", icon: "selection.pin.in.out", separatorBefore: !items.isEmpty) {
            term.selectAll()
        })
        let rest = extras.filter { $0.title != "问 WAI" }
        if let first = rest.first {
            items.append(DeskMenuItem(title: first.title, icon: first.icon, destructive: first.destructive,
                                      separatorBefore: true, action: first.action))
            items += rest.dropFirst()
        }
        show(items, window: window, location: location)
    }

    private static func standardItems(for text: NSTextView) -> [DeskMenuItem] {
        let hasSelection = text.selectedRange().length > 0
        let secure = text.delegate is NSSecureTextField
        var edits: [DeskMenuItem] = []
        if text.isEditable, hasSelection, !secure {
            edits.append(DeskMenuItem(title: "剪切", icon: "scissors") { text.cut(nil) })
        }
        if hasSelection, !secure {
            edits.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") { text.copy(nil) })
        } else if !text.isEditable, !text.string.isEmpty {
            // 只读文字没选中:复制整段
            edits.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") { copyToPasteboard(text.string) })
        }
        if text.isEditable, canPaste(into: text) {
            edits.append(DeskMenuItem(title: "粘贴", icon: "doc.on.clipboard") { text.paste(nil) })
        }
        guard !text.string.isEmpty else { return edits }
        return edits + [DeskMenuItem(title: "全选", icon: "selection.pin.in.out", separatorBefore: !edits.isEmpty) {
            text.selectAll(nil)
        }]
    }

    private static func canPaste(into text: NSTextView) -> Bool {
        // 主输入框还能把图片和文件收成附件
        let attachments: [NSPasteboard.PasteboardType] = text is SubmittableTextView ? [.fileURL, .tiff, .png] : []
        return NSPasteboard.general.availableType(from: text.readablePasteboardTypes + attachments) != nil
    }

    static func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: SwiftUI 的可选中文字

    /// `.textSelection(.enabled)` 的文字由这种视图承载,它自己实现复制和全选
    private static func isTextInteraction(_ view: NSView) -> Bool {
        String(describing: type(of: view)).contains("TextInteractionView")
            && view.responds(to: #selector(NSText.copy(_:)))
            && view.responds(to: #selector(NSText.selectAll(_:)))
    }

    private static func showInteractionMenu(_ view: NSView, window: NSWindow, location: NSPoint) {
        window.makeFirstResponder(view)
        let hasSelection = view.accessibilitySelectedText()?.isEmpty == false
        show([
            DeskMenuItem(title: "复制", icon: "doc.on.doc") {
                if !hasSelection { view.perform(#selector(NSText.selectAll(_:)), with: nil) }
                view.perform(#selector(NSText.copy(_:)), with: nil)
            },
            DeskMenuItem(title: "全选", icon: "selection.pin.in.out", separatorBefore: false) {
                view.perform(#selector(NSText.selectAll(_:)), with: nil)
            },
        ], window: window, location: location)
    }

    // MARK: 文件预览

    private static func showWebMenu(_ web: WKWebView, window: NSWindow, location: NSPoint) {
        window.makeFirstResponder(web)
        let extras = regionItems(in: window, at: location)
        web.evaluateJavaScript("String(getSelection()).length > 0") { result, _ in
            let hasSelection = result as? Bool ?? false
            var items: [DeskMenuItem] = []
            if hasSelection {
                items.append(DeskMenuItem(title: "复制", icon: "doc.on.doc") {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: web, from: nil)
                })
            }
            items.append(DeskMenuItem(title: "全选", icon: "selection.pin.in.out") {
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: web, from: nil)
            })
            if let first = extras.first {
                items.append(DeskMenuItem(title: first.title, icon: first.icon, destructive: first.destructive,
                                          separatorBefore: true, action: first.action))
                items += extras.dropFirst()
            }
            show(items, window: window, location: location)
        }
    }

    static func register(_ region: ContextMenuRegion.RegionView) {
        regions.add(region)
    }

    static func unregister(_ region: ContextMenuRegion.RegionView) {
        regions.remove(region)
    }

    private static func regionItems(in window: NSWindow, at location: NSPoint) -> [DeskMenuItem] {
        let hits = regions.allObjects.filter {
            $0.window === window && !$0.isHiddenOrHasHiddenAncestor
                && $0.bounds.contains($0.convert(location, from: nil))
        }
        let smallest = hits.min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
        return smallest?.items() ?? []
    }
}

/// 给一块区域补充右键菜单项(如预览的「框选回复」)。放在 `.background` 里,不接任何事件。
struct ContextMenuRegion: NSViewRepresentable {
    let items: () -> [DeskMenuItem]

    final class RegionView: NSView {
        var items: () -> [DeskMenuItem] = { [] }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> RegionView {
        let view = RegionView()
        view.items = items
        ContextMenuRouter.regions.add(view)
        return view
    }

    func updateNSView(_ view: RegionView, context: Context) {
        view.items = items
    }

    static func dismantleNSView(_ view: RegionView, coordinator: ()) {
        ContextMenuRouter.regions.remove(view)
    }
}

extension View {
    /// 右键这块区域时弹自绘菜单
    func deskContextMenu(align: DropdownMenu.Alignment = .leading, _ items: @escaping () -> [DeskMenuItem]) -> some View {
        overlay(DeskContextMenuArea(align: align, items: items))
    }
}

private struct DeskContextMenuArea: NSViewRepresentable {
    let align: DropdownMenu.Alignment
    let items: () -> [DeskMenuItem]

    func makeNSView(context: Context) -> RightClickCatcher.RightClickView {
        RightClickCatcher.RightClickView()
    }

    func updateNSView(_ view: RightClickCatcher.RightClickView, context: Context) {
        let align = align
        let items = items
        view.onRightClick = { [weak view] point in
            guard let view, let window = view.window else { return }
            let screen = window.convertPoint(toScreen: view.convert(point, to: nil))
            FloatingMenu.present(items(), anchor: NSRect(origin: screen, size: .zero), host: window,
                                 placement: FloatingMenu.Placement(align: align))
        }
    }
}

extension RightClickCatcher.RightClickView {
    /// 分发右键时也算命中
    static var isResolvingContextMenu: Bool { ContextMenuRouter.resolving }
}
