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
            if let operation = request["control"] as? String, let tab = panel.tabs.first,
               case .web = tab.kind {
                let session = panel.browserSession(for: tab)
                guard let url = session.currentURL, url.host == "127.0.0.1",
                      let origin = InternalRollContext.Pending.origin(url) else { send(["local": false]); continue }
                switch operation {
                case "targets", "endTurn":
                    if operation == "endTurn" { panel.endBrowserTurn(chat.id) }
                    let pages = panel.tabs.filter { if case .web = $0.kind { return true }; return false }
                    send(["highlight": pages.map { $0.browserTargets.contains(chat.id) },
                          "controlled": pages.map { $0.browserControl.acting },
                          "selected": pages.map { $0.id == panel.selectedID }])
                    continue
                case "take": session.userInput()
                case "return": session.control.handBack()
                case "manual":
                    // 用本机合成页重现原生输入与 CEF 控件回报，挂起调度以检查入队内容。
                    island.center.schedulingPaused = true
                    panel.roll.center = island.center
                    panel.syncScope(for: chat)
                    session.control.endTurn(chat.id)
                    _ = session.userInput()
                    for type in ["mousePressed", "mouseReleased"] {
                        _ = try? await session.cdp.call("Input.dispatchMouseEvent",
                            ["type": type, "x": 30, "y": 20, "button": "left", "clickCount": 1])
                    }
                    for _ in 0..<40 where panel.roll.changes[chat.id] == nil {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    send(["changes": panel.roll.changes[chat.id]?.map(\.summary) ?? [],
                          "idle": session.control.state == .idle, "waiting": panel.roll.waits[tab.id] != nil])
                    continue
                case "observe":
                    let wait = InternalRollContext.Pending(chat: chat, tab: tab.id, label: BrowserTools.label(for: tab.id),
                        target: .page(session, origin, "BENCH-COMPLETE"), next: "检查测试结果")
                    send(["matched": (try? await wait.pageMatches()) == true])
                    continue
                case "wait":
                    // 合成页只检查回执是否可投递，不启动真实模型。
                    island.center.schedulingPaused = true
                    panel.roll.center = island.center
                    let args = ["target": BrowserTools.label(for: tab.id), "text": "BENCH-COMPLETE", "next": "检查测试结果"]
                    let result = await DesktopToolDispatcher.shared.callTool("internal_watch", args,
                        callerKey: chat.id.uuidString, expectedRole: chat.role, permission: .bypass)
                    guard result.ok else { send(["state": result.message]); continue }
                case "complete":
                    _ = try? await session.cdp.call("Runtime.evaluate", ["expression": "document.querySelector('#bench-complete')?.click()"])
                    for _ in 0..<60 where panel.roll.waits[tab.id]?.result == nil {
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    send(["ready": panel.roll.waits[tab.id]?.result != nil])
                    continue
                case "cancel": session.control.onStopWaiting?()
                default: break
                }
                send(["state": session.control.state.label ?? "idle"])
                continue
            }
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
            // 仅隔离宿主的合成附件可自动通过文件审批卡，其他文件一律拒绝。
            let approval = Task { @MainActor in
                guard call.tool == "browser_upload", let home = ProcessInfo.processInfo.environment["WAI_HOME"] else { return }
                let fixtures = [home + "/fixture.txt", home + "/second.txt"]
                while !Task.isCancelled {
                    if let card = chat.pendingApproval {
                        let files = call.arguments["files"] as? [String] ?? []
                        let allowed = !files.isEmpty && files.allSatisfy { file in
                            fixtures.contains(file) && (try? String(contentsOfFile: file, encoding: .utf8)) == "BENCH-ONLY"
                        } && card.kind == .mcp && card.subject == "browser_upload"
                            && card.command.hasPrefix("WAI 要向 http://127.0.0.1:")
                        island.center.resolveCard(card, approve: allowed)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
            let result = await DesktopToolDispatcher.shared.callTool(call.tool, call.arguments,
                callerKey: chat.id.uuidString, expectedRole: chat.role, permission: .auto)
            approval.cancel()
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
