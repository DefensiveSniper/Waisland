import AppKit
import CEFBridge

// 仅在独立测试包中运行，浏览器资料和截图随本次任务清理。
@MainActor final class Bench: NSObject, NSApplicationDelegate {
    let panel = RightPanelModel()
    let island = IslandViewModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        BrowserTools.panel = panel
        DesktopToolDispatcher.shared.island = island
        Task { await serve() }
    }

    func send(_ result: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: result)
        print("@@bench " + String(decoding: data, as: UTF8.self))
        fflush(stdout)
    }

    func serve() async {
        guard BrowserRuntime.isSnapshotBrowser, BrowserRuntime.ensureStarted(),
              let policy = IslandToolPolicy.shared else { exit(2) }
        let chat = island.activeChat
        send(["ready": true])
        while let line = await Task.detached(operation: { readLine() }).value,
              let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
            if request["inspect"] != nil {
                var tabs: [[String: Any]] = []
                for tab in panel.tabs {
                    guard case .web = tab.kind else { continue }
                    let session = panel.browserSession(for: tab)
                    // 核验只读固定字段。页面脚本和模型均不能提供求值表达式。
                    let js = "JSON.stringify({url:location.href,state:document.body?.dataset.result,form:[document.querySelector('#my-text-id')?.value,document.querySelector('textarea')?.value,document.querySelector('#my-check-2')?.checked],todos:[...document.querySelectorAll('.todo-list li')].map(e=>e.innerText.trim()),expanded:document.querySelector('#js-lang-list-button')?.getAttribute('aria-expanded')})"
                    let reply = try? await session.cdp.call("Runtime.evaluate", ["expression": js, "returnByValue": true])
                    let value = (reply?["result"] as? [String: Any])?["value"] as? String
                    tabs.append(["tab": BrowserTools.label(for: tab.id), "data": value ?? "{}"])
                }
                send(["tabs": tabs])
                continue
            }
            guard let call = IslandInvocation(request), call.tool.hasPrefix("browser_"),
                  policy.permits(call.tool, role: chat.role, child: false, signal: false) else {
                send(ServerCall.tool("无效的浏览器调用", false))
                continue
            }
            let result = await DesktopToolDispatcher.shared.callTool(call.tool, call.arguments,
                callerKey: chat.id.uuidString, expectedRole: chat.role, permission: .auto)
            send(ServerCall.tool(result.message, result.ok))
        }
        for tab in panel.tabs { panel.close(tab.id) }
        BrowserRuntime.shutdown { exit(0) }
    }
}

MainActor.assumeIsolated { BrowserRuntime.loadFramework() }
let app = WAICEFApplication.shared
app.setActivationPolicy(.accessory)
SettingsKeys.registerDefaults()
let bench = MainActor.assumeIsolated { Bench() }
app.delegate = bench
app.run()
