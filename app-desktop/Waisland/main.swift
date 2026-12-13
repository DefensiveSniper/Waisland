import AppKit
import CEFBridge

// Entry point. Runs as a background "accessory" app: no Dock icon, no menu bar,
// just the floating island. (LSUIElement in Info.plist reinforces this.)
// 必须是第一件事:趁还没有别的线程装上 Chromium 框架(见 BrowserRuntime.loadFramework)。
MainActor.assumeIsolated { BrowserRuntime.loadFramework() }

// 应用对象用 WAICEFApplication:内置浏览器的 Chromium 内核要求 NSApplication 实现 CefAppProtocol,
// 必须在第一次取 NSApp 时就是它。
let app = WAICEFApplication.shared
app.setActivationPolicy(.accessory)

// Register notification/sound defaults for every entry path (incl. the headless
// snapshot/selfcheck branches below), before anything reads them.
SettingsKeys.registerDefaults()

// Dev aid: `WAI_RENDER_DIR=/path` renders state snapshots offscreen and exits.
if let dir = ProcessInfo.processInfo.environment["WAI_RENDER_DIR"] {
    MainActor.assumeIsolated {            // top-level already runs on the main thread
        PreviewRenderer.renderAll(toDirectory: dir)
    }
    exit(0)
}
if let dir = ProcessInfo.processInfo.environment["WAI_SNAPSHOT_DIR"] {
    MainActor.assumeIsolated {
        SnapshotRenderer.snapshot(toDirectory: dir)
        SnapshotRenderer.snapshotCredentials(dir: URL(fileURLWithPath: dir))
    }
    exit(0)
}
if let scenario = ProcessInfo.processInfo.environment["WAI_PERF"] {
    MainActor.assumeIsolated {
        PerfProbe.run(scenario)
    }
    exit(0)
}
if ProcessInfo.processInfo.environment["WAI_SELFCHECK"] != nil {
    let passed = MainActor.assumeIsolated {
        let controller = IslandWindowController()
        return controller.runLayoutSelfCheck()
    }
    exit(passed ? 0 : 1)
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()
