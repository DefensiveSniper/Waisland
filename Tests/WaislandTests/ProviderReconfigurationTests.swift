import XCTest
@testable import Waisland

final class ProviderReconfigurationTests: XCTestCase {
    /// 构造测试专用 bridge 配置；假 app-server 只验证 JSON-RPC 生命周期，不访问真实上游。
    private func config(binaryURL: URL, workingDirectory: URL, model: String) -> AppServerBridge.Config {
        AppServerBridge.Config(
            binaryURL: binaryURL,
            workingDirectory: workingDirectory,
            model: model,
            baseURL: "http://provider.test/v1",
            apiKey: nil,
            wireApi: "responses",
            anthropicBeta: nil,
            instructionsFile: nil,
            permission: .auto
        )
    }

    func testThreadConfigSyncsBothCodeModeFlags() throws {
        let suite = "CodeMode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cfg = config(binaryURL: URL(fileURLWithPath: "/usr/bin/false"),
                         workingDirectory: FileManager.default.temporaryDirectory, model: "test")
        let bridge = AppServerBridge(config: cfg)
        for enabled in [true, false] {
            defaults.set(enabled, forKey: SettingsKeys.codeModeEnabled)
            let overrides = bridge.threadConfigOverrides(for: cfg, defaults: defaults)
            XCTAssertEqual(overrides["features.code_mode"] as? Bool, enabled)
            XCTAssertEqual(overrides["features.code_mode_only"] as? Bool, enabled)
        }
    }

    /// 写入一个最小 JSON-RPC stdio 服务：记录所有请求，并按原 id 回应 initialize/thread 请求。
    private func writeFakeAppServer(at scriptURL: URL, logURL: URL) throws {
        let escapedLog = logURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM INT
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(escapedLog)'
          case "$line" in
            *'"id":'*)
              id=$(printf '%s\\n' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
          esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptURL.path)
    }

    /// 验证切换 Provider/model 后，新 app-server 恢复原 thread，且不会发送 thread/start。
    func testReconfigureResumesExistingThreadWithNewModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-provider-reconfigure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstScript = root.appendingPathComponent("first-server.sh")
        let secondScript = root.appendingPathComponent("second-server.sh")
        let firstLog = root.appendingPathComponent("first.jsonl")
        let secondLog = root.appendingPathComponent("second.jsonl")
        try writeFakeAppServer(at: firstScript, logURL: firstLog)
        try writeFakeAppServer(at: secondScript, logURL: secondLog)

        let bridge = AppServerBridge(
            config: config(binaryURL: firstScript, workingDirectory: root, model: "old-model"))
        try await bridge.resumeThread(id: "thread-preserved")
        try await bridge.reconfigure(
            with: config(binaryURL: secondScript, workingDirectory: root, model: "new-model"))
        bridge.shutdown()

        let requests = try String(contentsOf: secondLog, encoding: .utf8)
            .replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(requests.contains("\"method\":\"thread/resume\""))
        XCTAssertTrue(requests.contains("\"threadId\":\"thread-preserved\""))
        XCTAssertTrue(requests.contains("\"model\":\"new-model\""))
        XCTAssertFalse(requests.contains("\"method\":\"thread/start\""))
    }

    /// 验证应用新上游配置只重建 bridge，不清空当前 transcript、草稿或附件。
    @MainActor
    func testApplyProviderSettingsPreservesComposerAndTranscript() async {
        let viewModel = IslandViewModel()
        viewModel.agent = AppServerBridge(config: config(
            binaryURL: URL(fileURLWithPath: "/usr/bin/false"),
            workingDirectory: FileManager.default.temporaryDirectory,
            model: "old-model"
        ))
        let originalMessage = ChatMessage(role: .assistant, text: "保留的历史")
        viewModel.messages = [originalMessage]
        viewModel.input = "保留的草稿"
        let attachmentURL = FileManager.default.temporaryDirectory.appendingPathComponent("draft.txt")
        viewModel.attachments = [Attachment(url: attachmentURL)]

        viewModel.applyAgentSettings()
        for _ in 0..<100 where viewModel.isReconfiguringAgent {
            await Task.yield()
        }

        XCTAssertFalse(viewModel.isReconfiguringAgent)
        XCTAssertEqual(viewModel.messages.map(\.id), [originalMessage.id])
        XCTAssertEqual(viewModel.input, "保留的草稿")
        XCTAssertEqual(viewModel.attachments.map(\.url), [attachmentURL])
    }
}
