// 长链路 CU 基准靶子:确定性 AX 界面(输入框 + Add 按钮 + 计数标签 + 条目列表)。
// 刻意不用任何敏感词标签(add/count/row),避免触发破坏性闸门干扰基准。
import AppKit

final class BenchDelegate: NSObject, NSApplicationDelegate {
    let field = NSTextField(frame: .zero)
    let addButton = NSButton(title: "Add", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "count: 0")
    let rows = NSStackView()
    var count = 0
    var window: NSWindow?

    func applicationDidFinishLaunching(_ note: Notification) {
        let win = NSWindow(
            contentRect: NSRect(x: 240, y: 240, width: 420, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "WaiBenchTarget"

        field.placeholderString = "Item name"
        field.setAccessibilityIdentifier("bench.field")
        addButton.target = self
        addButton.action = #selector(add)
        addButton.setAccessibilityIdentifier("bench.add")
        countLabel.setAccessibilityIdentifier("bench.count")
        countLabel.setAccessibilityLabel("count: 0")

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 4

        let root = NSStackView(views: [field, addButton, countLabel, rows])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: 240).isActive = true

        win.contentView = root
        win.makeKeyAndOrderFront(nil)
        window = win
    }

    @objc func add() {
        let name = field.stringValue.isEmpty ? "item" : field.stringValue
        count += 1
        let text = "count: \(count)"
        countLabel.stringValue = text
        countLabel.setAccessibilityLabel(text)
        let row = NSTextField(labelWithString: "row \(count): \(name)")
        row.setAccessibilityIdentifier("bench.row.\(count)")
        rows.addArrangedSubview(row)
        field.stringValue = ""
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = BenchDelegate()
app.delegate = delegate
app.run()
