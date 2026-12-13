import XCTest
import SwiftUI
import AppKit
@testable import Waisland

/// 模型提供商列表的真实界面：新增行点「添加」后草稿被移走的那一帧不能崩。
@MainActor
final class ModelProvidersSectionTests: XCTestCase {
    private var window: NSWindow?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        KeychainStore.bypass = true
        let p = ModelProvider(name: "cpa", baseURL: "https://cpa.example/v1", wireApi: ModelProvider.autoWire,
                              models: ["gpt-5.5"], enabled: ["gpt-5.5"])
        ModelProviderStore.save([p])
        UserDefaults.standard.set(p.id.uuidString, forKey: SettingsKeys.chatProviderID)
    }

    override func tearDown() {
        window?.orderOut(nil)
        window = nil
        ModelProvidersSection.snapshotState = .none
        for k in [ModelProviderStore.storeKey, SettingsKeys.chatProviderID] {
            UserDefaults.standard.removeObject(forKey: k)
        }
        KeychainStore.bypass = false
        super.tearDown()
    }

    func testAddingProviderFromTemplateDoesNotCrash() {
        ModelProvidersSection.snapshotState = .addFromTemplate
        host()
        // 模板草稿在出现 0.3 秒后才加入;等它落盘再断言,否则负载高时会提前断言,并把这次加入漏进下一个测试
        settle(until: { ModelProviderStore.load().count >= 2 })

        let saved = ModelProviderStore.load()
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.last?.name, "OpenAI")
        XCTAssertEqual(saved.last?.baseURL, "https://api.openai.com/v1")
    }

    /// 展开着的那一家被删掉时，编辑区在移走前那一帧读不到它，不能越界。
    func testRemovingExpandedProviderDoesNotCrash() {
        let other = ModelProvider(name: "other", baseURL: "https://other.example/v1", wireApi: "responses",
                                  models: ["m"], enabled: ["m"])
        ModelProviderStore.save([other] + ModelProviderStore.load())
        ModelProvidersSection.snapshotState = .expandFirst
        host()
        settle()
        ModelProviderStore.remove(id: other.id)
        settle()
        XCTAssertEqual(ModelProviderStore.load().map(\.name), ["cpa"])
    }

    private func host() {
        let host = NSHostingView(rootView: Form { ModelProvidersSection() }.formStyle(.grouped)
            .frame(width: 520, height: 900))
        // 有标题栏的窗口会被系统拉回屏幕可见区,跑测试时弹出来;无边框窗口才真正留在离屏坐标
        let w = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 900),
                         styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFrontRegardless()
        window = w
    }

    /// 跑主循环让界面与延迟任务走完:给了条件就等到成立(上限 timeout),否则固定跑 1 秒
    private func settle(until done: (() -> Bool)? = nil, timeout: TimeInterval = 10) {
        let deadline = Date().addingTimeInterval(timeout)
        var rounds = 0
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.displayIfNeeded()
            rounds += 1
            if let done { if done() { break } } else if rounds >= 10 { break }
        }
    }
}
