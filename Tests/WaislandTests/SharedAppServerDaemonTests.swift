import XCTest
@testable import Waisland

/// 多会话复用单一共享 `wai-app-server` 守护进程的回归测试。
final class SharedAppServerDaemonTests: XCTestCase {

    /// 支持多 threadId 复用、统计启动次数、按 threadId 回传 delta/completed 并响应 thread/unsubscribe 的假内核。
    private func writeMultiplexServer(
        at scriptURL: URL,
        spawnLog: URL,
        rpcLog: URL,
        eofMarker: URL,
        argsLog: URL? = nil,
        delayedToolCallOnUnsubscribe: Bool = false,
        turnGateFile: URL? = nil
    ) throws {
        let argsDump = argsLog.map { "printf '%s\\n' \"$*\" >> \"\($0.path)\"" } ?? ""
        let delayedHook = delayedToolCallOnUnsubscribe
            ? """
                  utid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
                  printf '{"id":%s,"result":{"status":"unsubscribed"}}\\n' "$id"
                  printf '{"id":9001,"method":"island/tool/call","params":{"threadId":"%s","turnId":"T-late","callId":"c-late","tool":"sidechats_list","arguments":{}}}\\n' "$utid"
            """
            : """
                  printf '{"id":%s,"result":{"status":"unsubscribed"}}\\n' "$id"
            """
        let gateWait = turnGateFile.map {
            """
                  while [ -f "\($0.path)" ]; do sleep 0.05; done
            """
        } ?? ""
        let script = """
        #!/bin/sh
        echo "$$" >> "\(spawnLog.path)"
        \(argsDump)
        thread_seq=0
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "\(rpcLog.path)"
          id=$(printf '%s\\n' "$line" | sed -nE 's/.*"id":([0-9]+).*/\\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
            *'"method":"thread\\/start"'*)
              thread_seq=$((thread_seq + 1))
              printf '{"id":%s,"result":{"thread":{"id":"thread-%s"}}}\\n' "$id" "$thread_seq"
              ;;
            *'"method":"thread\\/resume"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\\n' "$id" "$tid"
              ;;
            *'"method":"thread\\/unsubscribe"'*)
        \(delayedHook)
              ;;
            *'"method":"mcpServerStatus\\/list"'*)
              printf '{"id":%s,"result":{"data":[{"name":"waisland","tools":{"recall":{}}}]}}\\n' "$id"
              ;;
            *'"method":"turn\\/start"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
        \(gateWait)
              printf '{"method":"item/agentMessage/delta","params":{"threadId":"%s","turnId":"T-%s","itemId":"m-%s","delta":"reply-for-%s"}}\\n' "$tid" "$id" "$id" "$tid"
              printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
              ;;
            *'"method":'*'"id":'*|*'"id":'*'"method":'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
          esac
        done
        printf 'eof' > "\(eofMarker.path)"
        exit 0
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    }

    private func collectReply(_ bridge: AppServerBridge, message: String) async -> String {
        var text = ""
        for await event in bridge.reply(to: message) {
            if case .token(let chunk) = event { text += chunk }
            if case .replaceText(let full) = event { text = full }
            if case .done = event { break }
            if case .error(let msg) = event { XCTFail("unexpected error: \(msg)") }
        }
        return text
    }

    /// 两条 bridge 共用同一 binaryURL：只拉起 1 个子进程，事件按 threadId 隔离；
    /// 关掉第一条只卸载其线程、不杀进程；关掉最后一条才发 stdin EOF 退出守护进程。
    func testMultipleBridgesShareOneDaemonAndUnloadIndependently() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-daemon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("multiplex-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let eofMarker = root.appendingPathComponent("eof.marker")
        try writeMultiplexServer(at: script, spawnLog: spawnLog, rpcLog: rpcLog, eofMarker: eofMarker)

        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        bridgeA.setSessionKey("sess-a", role: .main)
        bridgeB.setSessionKey("sess-b", role: .side)

        async let replyA = collectReply(bridgeA, message: "hello A")
        async let replyB = collectReply(bridgeB, message: "hello B")
        let (textA, textB) = await (replyA, replyB)

        let tidA = try XCTUnwrap(bridgeA.currentThreadID)
        let tidB = try XCTUnwrap(bridgeB.currentThreadID)
        XCTAssertNotEqual(tidA, tidB, "两条会话必须拿到各自的线程 id")
        XCTAssertEqual(textA, "reply-for-\(tidA)")
        XCTAssertEqual(textB, "reply-for-\(tidB)")

        let spawns = try String(contentsOf: spawnLog, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawns.count, 1, "两条并发会话只应拉起 1 个共享守护进程")

        // 重配置 bridgeA（换模型、同一 binary）：仅卸载并恢复 bridgeA，不重启守护进程。
        var newCfg = TestAppServer.config(binaryURL: script, root: root)
        newCfg.model = "new-side-model"
        try await bridgeA.reconfigure(with: newCfg)
        XCTAssertEqual(bridgeA.currentThreadID, tidA)
        let spawnsAfterReconfig = try String(contentsOf: spawnLog, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsAfterReconfig.count, 1, "同二进制重配置不应重启共享守护进程")

        // 关掉 bridgeA：只卸载 tidA，守护进程保持存活，bridgeB 仍可正常跑 turn。
        if let tokenA = bridgeA.beginShutdown() {
            AppServerBridge.awaitShutdown(tokenA, grace: 5)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: eofMarker.path),
                       "还有其他活跃会话时不应关闭共享守护进程")
        let textB2 = await collectReply(bridgeB, message: "still alive")
        XCTAssertEqual(textB2, "reply-for-\(tidB)")

        // 关掉最后一条 bridgeB：发 stdin EOF，守护进程干净退出。
        let tokenB = try XCTUnwrap(bridgeB.beginShutdown())
        AppServerBridge.awaitShutdown(tokenB, grace: 5)
        XCTAssertFalse(tokenB.process.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eofMarker.path),
                      "最后一条会话关闭后应向守护进程发 EOF 令其自行退出")

        let rpcs = try String(contentsOf: rpcLog, encoding: .utf8)
            .replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(rpcs.contains("\"method\":\"thread/unsubscribe\""))
        XCTAssertTrue(rpcs.contains("\"unload\":true"))
        XCTAssertTrue(rpcs.contains("\"island_lane\":\"main\""))
        XCTAssertTrue(rpcs.contains("\"island_lane\":\"side\""))
    }

    /// 会话 A 关闭后延迟到达的 A 工具请求绝不回退给仅剩的会话 B，应由守护进程直接拒绝。
    func testDelayedToolCallAfterSessionAClosesIsRejectedAndNotRoutedToSessionB() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("orphan-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let eofMarker = root.appendingPathComponent("eof.marker")
        try writeMultiplexServer(
            at: script,
            spawnLog: spawnLog,
            rpcLog: rpcLog,
            eofMarker: eofMarker,
            delayedToolCallOnUnsubscribe: true
        )

        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        bridgeA.setSessionKey("sess-a", role: .main)
        bridgeB.setSessionKey("sess-b", role: .side)
        defer {
            if let token = bridgeB.beginShutdown() {
                AppServerBridge.awaitShutdown(token, grace: 5)
            }
        }

        _ = await collectReply(bridgeA, message: "hi A")
        _ = await collectReply(bridgeB, message: "hi B")
        let tidB = try XCTUnwrap(bridgeB.currentThreadID)

        // 关闭 A：假内核在回完 thread/unsubscribe 后立即吐出一条带 tidA 的延迟 island/tool/call（id=9001）。
        if let tokenA = bridgeA.beginShutdown() {
            AppServerBridge.awaitShutdown(tokenA, grace: 5)
        }

        // 等待守护进程将 9001 的拒绝响应写回内核 stdin。
        var rejectedLine: String?
        for _ in 0..<100 {
            let content = (try? String(contentsOf: rpcLog, encoding: .utf8)) ?? ""
            if let hit = content.split(whereSeparator: \.isNewline).first(where: { $0.contains("\"id\":9001") }) {
                rejectedLine = String(hit)
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let line = try XCTUnwrap(rejectedLine, "延迟到达的已关闭会话工具请求必须收到拒绝应答")
        XCTAssertTrue(line.contains("\"success\":false"), "延迟工具请求必须以失败拒掉而非交由 B 执行，实际：\(line)")
        XCTAssertTrue(line.contains("会话已关闭"), "拒绝响应应标明会话已关闭，实际：\(line)")

        // B 的正常对话不受影响。
        let textB = await collectReply(bridgeB, message: "B still works")
        XCTAssertEqual(textB, "reply-for-\(tidB)")
    }

    /// 进程级环境变量在有会话忙碌时变更，先记挂待重启；待所有会话空闲后自动应用并重起守护进程。
    func testEnvChangeAppliesAfterBusySessionBecomesIdle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults.standard
        let originalCU = defaults.object(forKey: SettingsKeys.computerUseEnabled)
        defer {
            if let originalCU { defaults.set(originalCU, forKey: SettingsKeys.computerUseEnabled) }
            else { defaults.removeObject(forKey: SettingsKeys.computerUseEnabled) }
        }
        defaults.set(false, forKey: SettingsKeys.computerUseEnabled)

        let script = root.appendingPathComponent("env-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let eofMarker = root.appendingPathComponent("eof.marker")
        let gateFile = root.appendingPathComponent("turn.gate")
        try writeMultiplexServer(
            at: script,
            spawnLog: spawnLog,
            rpcLog: rpcLog,
            eofMarker: eofMarker,
            turnGateFile: gateFile
        )

        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            bridgeA.shutdown()
            if let token = bridgeB.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        // 先启动守护进程并完成第一轮，确保两会话在线。
        _ = await collectReply(bridgeA, message: "warm")
        XCTAssertEqual((try String(contentsOf: spawnLog, encoding: .utf8)).split(whereSeparator: \.isNewline).count, 1)

        // 放上门闩，让 B 的 turn 卡在执行中。
        FileManager.default.createFile(atPath: gateFile.path, contents: Data())
        let busyTask = Task { await self.collectReply(bridgeB, message: "busy B") }
        for _ in 0..<100 where !bridgeB.hasActiveTurn {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(bridgeB.hasActiveTurn)

        // B 忙碌期间修改进程级开关并触发检查：不能打断 B。
        defaults.set(true, forKey: SettingsKeys.computerUseEnabled)
        await SharedAppServerDaemon.daemon(for: script).restartIfEnvChanged()
        XCTAssertEqual((try String(contentsOf: spawnLog, encoding: .utf8)).split(whereSeparator: \.isNewline).count, 1,
                       "有会话忙碌时不应立即重启守护进程")

        // 放开门闩让 B 结束 turn，随后 A 起新一轮应以新环境重启守护进程。
        try? FileManager.default.removeItem(at: gateFile)
        _ = await busyTask.value
        _ = await collectReply(bridgeA, message: "after env change")

        let spawnsAfter = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsAfter.count, 2, "全部会话空闲后应按新环境重启守护进程")
    }

    /// MCP 列表查询：未建线程时依赖守护进程默认内置 waisland 配置；已有活动线程时透传 threadId。
    func testMcpStatusIncludesBuiltInDefaultAndForwardsActiveThreadId() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("mcp-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let argsLog = root.appendingPathComponent("args.log")
        let eofMarker = root.appendingPathComponent("eof.marker")
        try writeMultiplexServer(
            at: script,
            spawnLog: spawnLog,
            rpcLog: rpcLog,
            eofMarker: eofMarker,
            argsLog: argsLog
        )

        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            if let token = bridge.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        // 尚未建线程前（例如刚启动打开「设置 · 扩展」）：应能查到内置服务，且守护进程参数含 waisland MCP 地址。
        let preServers = try await bridge.listExtensionsMcpServers()
        XCTAssertEqual(preServers.first?["name"] as? String, "waisland")
        let daemonArgs = try String(contentsOf: argsLog, encoding: .utf8)
        XCTAssertTrue(daemonArgs.contains("mcp_servers.waisland.url="),
                      "守护进程默认启动参数应保留内置 waisland MCP 地址，便于建线程前查询")

        // 建线程后查询：应携带当前 threadId。
        _ = await collectReply(bridge, message: "start thread")
        let tid = try XCTUnwrap(bridge.currentThreadID)
        _ = try await bridge.listMcpTools()
        let rpcs = try String(contentsOf: rpcLog, encoding: .utf8)
            .replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(rpcs.contains("\"method\":\"mcpServerStatus/list\"") && rpcs.contains("\"threadId\":\"\(tid)\""),
                      "有活动线程时 mcpServerStatus/list 应透传 threadId")
    }

    /// 父回合已结束但派生的子智能体仍在跑时，环境变更不得重启守护进程；子回合结束后才生效。
    func testEnvChangeWaitsForActiveChildSubagentTurnBeforeRestarting() async throws {
        try await checkDeferredRestart(command: false)
    }

    func testEnvChangeWaitsForBackgroundCommandAfterTurnEnd() async throws {
        try await checkDeferredRestart(command: true)
    }

    private func checkDeferredRestart(command: Bool) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-child-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults.standard
        let originalCU = defaults.object(forKey: SettingsKeys.computerUseEnabled)
        defer {
            if let originalCU { defaults.set(originalCU, forKey: SettingsKeys.computerUseEnabled) }
            else { defaults.removeObject(forKey: SettingsKeys.computerUseEnabled) }
        }
        defaults.set(false, forKey: SettingsKeys.computerUseEnabled)

        let script = root.appendingPathComponent("child-env-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let childGate = root.appendingPathComponent("child.gate")
        let serverScript = """
        #!/bin/sh
        echo "$$" >> "\(spawnLog.path)"
        thread_seq=0
        while IFS= read -r line; do
          id=$(printf '%s\\n' "$line" | sed -nE 's/.*"id":([0-9]+).*/\\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
            *'"method":"thread\\/start"'*)
              thread_seq=$((thread_seq + 1))
              printf '{"id":%s,"result":{"thread":{"id":"thread-%s"}}}\\n' "$id" "$thread_seq"
              ;;
            *'"method":"thread\\/resume"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\\n' "$id" "$tid"
              ;;
            *'"method":"thread\\/unsubscribe"'*)
              printf '{"id":%s,"result":{"status":"unsubscribed"}}\\n' "$id"
              ;;
            *'"method":"turn\\/start"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              if printf '%s' "$line" | grep -q 'spawn-command'; then
                printf '{"method":"item/started","params":{"threadId":"%s","turnId":"T-%s","item":{"type":"commandExecution","id":"bg","processId":"31","command":"sleep 1","status":"inProgress"}}}\\n' "$tid" "$id"
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
                (
                  while [ -f "\(childGate.path)" ]; do sleep 0.05; done
                  printf '{"method":"item/completed","params":{"threadId":"%s","turnId":"T-%s","item":{"type":"commandExecution","id":"bg","processId":"31","command":"sleep 1","status":"completed","exitCode":0}}}\\n' "$tid" "$id"
                ) &
              elif printf '%s' "$line" | grep -q 'spawn-child'; then
                printf '{"method":"item/started","params":{"threadId":"%s","turnId":"T-%s","item":{"type":"collabAgentToolCall","id":"c-1","tool":"spawnAgent","status":"inProgress","receiverThreadIds":["child-1"]}}}\\n' "$tid" "$id"
                printf '{"method":"thread/started","params":{"thread":{"id":"child-1","parentThreadId":"%s"}}}\\n' "$tid"
                printf '{"method":"turn/started","params":{"threadId":"child-1","turn":{"id":"CT-1"}}}\\n'
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
                (
                  while [ -f "\(childGate.path)" ]; do sleep 0.05; done
                  printf '{"method":"turn/completed","params":{"threadId":"child-1","turn":{"id":"CT-1"}}}\\n'
                ) &
              else
                printf '{"method":"item/agentMessage/delta","params":{"threadId":"%s","turnId":"T-%s","itemId":"m-%s","delta":"ok-%s"}}\\n' "$tid" "$id" "$id" "$tid"
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
              fi
              ;;
            *'"method":'*'"id":'*|*'"id":'*'"method":'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
          esac
        done
        exit 0
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        FileManager.default.createFile(atPath: childGate.path, contents: Data())
        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            try? FileManager.default.removeItem(at: childGate)
            bridgeA.shutdown()
            if let token = bridgeB.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        // A 派生 child-1 后父回合结束，但 child-1 仍在跑。
        _ = await collectReply(bridgeA, message: command ? "spawn-command" : "spawn-child")
        XCTAssertTrue(bridgeA.hasActiveTurn, "父回合结束但子智能体仍在跑时，bridgeA 仍应视为忙碌")

        // 此时改进程级开关并尝试延迟重启与新会话 attach，均不得重启守护进程。
        defaults.set(true, forKey: SettingsKeys.computerUseEnabled)
        await SharedAppServerDaemon.daemon(for: script).restartIfEnvChanged()
        _ = await collectReply(bridgeB, message: "normal B turn")
        let spawnsDuringChild = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsDuringChild.count, 1, "子智能体仍在运行时不应重启守护进程")

        // 放行子智能体完成，等 bridgeA 空闲后再发一轮，确认守护进程已按新环境重启。
        try? FileManager.default.removeItem(at: childGate)
        for _ in 0..<100 where bridgeA.hasActiveTurn {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(bridgeA.hasActiveTurn)
        _ = await collectReply(bridgeB, message: "after child done")

        let spawnsAfterChild = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsAfterChild.count, 2, "子智能体完成后应自动按新环境重启守护进程")
    }

    /// 另一会话保活守护进程时，侧聊快速休眠并立刻唤醒：必须等旧卸载完成后再发 thread/resume，唤醒后发消息正常。
    func testRapidHibernateAndWakeWaitsForUnloadBeforeResumeWhileOtherSessionKeepsDaemonAlive() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-rapid-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("rapid-wake-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let loadedDir = root.appendingPathComponent("loaded")
        try FileManager.default.createDirectory(at: loadedDir, withIntermediateDirectories: true)

        // 假内核按真实状态维护 loaded/<tid>：unsubscribe 延迟 0.2s 后删文件并应答；
        // 若旧 unsubscribe 晚于 resume 到达会把刚恢复的线程删掉，导致后续 turn/start 报错。
        let serverScript = """
        #!/bin/sh
        echo "$$" >> "\(spawnLog.path)"
        thread_seq=0
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "\(rpcLog.path)"
          id=$(printf '%s\\n' "$line" | sed -nE 's/.*"id":([0-9]+).*/\\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
            *'"method":"thread\\/start"'*)
              thread_seq=$((thread_seq + 1))
              tid="thread-$thread_seq"
              : > "\(loadedDir.path)/$tid"
              printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\\n' "$id" "$tid"
              ;;
            *'"method":"thread\\/resume"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              : > "\(loadedDir.path)/$tid"
              printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\\n' "$id" "$tid"
              ;;
            *'"method":"thread\\/unsubscribe"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              sleep 0.2
              rm -f "\(loadedDir.path)/$tid"
              printf '{"id":%s,"result":{"status":"unsubscribed"}}\\n' "$id"
              ;;
            *'"method":"turn\\/start"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              if [ ! -f "\(loadedDir.path)/$tid" ]; then
                printf '{"id":%s,"error":{"code":-32600,"message":"thread not found: %s"}}\\n' "$id" "$tid"
              else
                printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
                printf '{"method":"item/agentMessage/delta","params":{"threadId":"%s","turnId":"T-%s","itemId":"m-%s","delta":"reply-for-%s"}}\\n' "$tid" "$id" "$id" "$tid"
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
              fi
              ;;
            *'"method":'*'"id":'*|*'"id":'*'"method":'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
          esac
        done
        exit 0
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let mainBridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let sideBridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        mainBridge.setSessionKey("main-key", role: .main)
        sideBridge.setSessionKey("side-key", role: .side)
        defer {
            sideBridge.shutdown()
            if let token = mainBridge.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(mainBridge, message: "keep daemon alive")
        _ = await collectReply(sideBridge, message: "side initial")
        let sideTid = try XCTUnwrap(sideBridge.currentThreadID)

        // 模拟侧聊休眠后立即唤醒发消息：shutdown() 异步收尾，紧接着 prepareResume + reply。
        sideBridge.shutdown()
        sideBridge.prepareResume(id: sideTid)
        let replyAfterWake = await collectReply(sideBridge, message: "woke up fast")
        XCTAssertEqual(replyAfterWake, "reply-for-\(sideTid)", "快速休眠再唤醒后必须能正常续聊，不能被旧卸载关掉")

        // 确认主会话全程保活同一守护进程，且 RPC 顺序严格为先 unsubscribe 后 resume。
        let spawns = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawns.count, 1, "主会话在线时侧聊休眠再唤醒不应重起守护进程")

        let lines = (try String(contentsOf: rpcLog, encoding: .utf8))
            .replacingOccurrences(of: "\\/", with: "/")
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        let unsubIdx = try XCTUnwrap(lines.firstIndex {
            $0.contains("\"method\":\"thread/unsubscribe\"") && $0.contains("\"\(sideTid)\"")
        })
        let resumeIdx = try XCTUnwrap(lines.firstIndex {
            $0.contains("\"method\":\"thread/resume\"") && $0.contains("\"\(sideTid)\"")
        })
        XCTAssertLessThan(unsubIdx, resumeIdx, "旧 thread/unsubscribe 必须严格先于新 thread/resume")

        let mainTid = try XCTUnwrap(mainBridge.currentThreadID)
        let mainReply = await collectReply(mainBridge, message: "main still works")
        XCTAssertEqual(mainReply, "reply-for-\(mainTid)")
    }

    /// 子智能体 A1 派生孙线程 A2 且 A1 已结束、A2 仍在跑时，修改代理不得重启守护进程，直到 A2 结束才重启。
    func testEnvChangeWaitsForGrandchildSubagentAfterChildFinishes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-grandchild-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults.standard
        let originalProxy = defaults.object(forKey: SettingsKeys.proxyURL)
        let originalProxyEnabled = defaults.object(forKey: SettingsKeys.proxyEnabled)
        defer {
            if let originalProxy { defaults.set(originalProxy, forKey: SettingsKeys.proxyURL) }
            else { defaults.removeObject(forKey: SettingsKeys.proxyURL) }
            if let originalProxyEnabled { defaults.set(originalProxyEnabled, forKey: SettingsKeys.proxyEnabled) }
            else { defaults.removeObject(forKey: SettingsKeys.proxyEnabled) }
        }
        defaults.set(false, forKey: SettingsKeys.proxyEnabled)
        defaults.removeObject(forKey: SettingsKeys.proxyURL)

        let script = root.appendingPathComponent("grandchild-env-server.sh")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let grandchildGate = root.appendingPathComponent("grandchild.gate")
        let serverScript = """
        #!/bin/sh
        echo "$$" >> "\(spawnLog.path)"
        thread_seq=0
        while IFS= read -r line; do
          id=$(printf '%s\\n' "$line" | sed -nE 's/.*"id":([0-9]+).*/\\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
            *'"method":"thread\\/start"'*)
              thread_seq=$((thread_seq + 1))
              printf '{"id":%s,"result":{"thread":{"id":"thread-%s"}}}\\n' "$id" "$thread_seq"
              ;;
            *'"method":"thread\\/resume"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\\n' "$id" "$tid"
              ;;
            *'"method":"thread\\/unsubscribe"'*)
              printf '{"id":%s,"result":{"status":"unsubscribed"}}\\n' "$id"
              ;;
            *'"method":"turn\\/start"'*)
              tid=$(printf '%s\\n' "$line" | sed -nE 's/.*"threadId":"([^"]+)".*/\\1/p')
              printf '{"id":%s,"result":{"turn":{"id":"T-%s"}}}\\n' "$id" "$id"
              if printf '%s' "$line" | grep -q 'spawn-tree'; then
                # 贴近真实内核：A1 在 spawnAgent 完成事件中才返回 A2 ID，且无 thread/started(parentThreadId)。
                printf '{"method":"item/completed","params":{"threadId":"%s","turnId":"T-%s","item":{"type":"collabAgentToolCall","id":"c-a1","tool":"spawnAgent","status":"completed","receiverThreadIds":["child-a1"]}}}\\n' "$tid" "$id"
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
                printf '{"method":"turn/started","params":{"threadId":"child-a1","turn":{"id":"CT-a1"}}}\\n'
                printf '{"method":"item/completed","params":{"threadId":"child-a1","turnId":"CT-a1","item":{"type":"collabAgentToolCall","id":"c-a2","tool":"spawnAgent","status":"completed","receiverThreadIds":["grandchild-a2"]}}}\\n'
                printf '{"method":"turn/completed","params":{"threadId":"child-a1","turn":{"id":"CT-a1"}}}\\n'
                (
                  while [ -f "\(grandchildGate.path)" ]; do sleep 0.05; done
                  printf '{"method":"turn/completed","params":{"threadId":"grandchild-a2","turn":{"id":"GT-a2"}}}\\n'
                ) &
              else
                printf '{"method":"item/agentMessage/delta","params":{"threadId":"%s","turnId":"T-%s","itemId":"m-%s","delta":"ok-%s"}}\\n' "$tid" "$id" "$id" "$tid"
                printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"T-%s"}}}\\n' "$tid" "$id"
              fi
              ;;
            *'"method":'*'"id":'*|*'"id":'*'"method":'*)
              printf '{"id":%s,"result":{}}\\n' "$id"
              ;;
          esac
        done
        exit 0
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        FileManager.default.createFile(atPath: grandchildGate.path, contents: Data())
        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            try? FileManager.default.removeItem(at: grandchildGate)
            bridgeA.shutdown()
            if let token = bridgeB.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(bridgeA, message: "spawn-tree")
        // 等 A1 完成事件到达后再改代理，此时 A1 已结束、仅孙线程 A2 仍在运行。
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(bridgeA.hasActiveTurn, "A1 已结束但孙线程 A2 仍在运行时，bridgeA 必须保持忙碌")

        defaults.set(true, forKey: SettingsKeys.proxyEnabled)
        defaults.set("http://127.0.0.1:7890", forKey: SettingsKeys.proxyURL)
        await SharedAppServerDaemon.daemon(for: script).restartIfEnvChanged()
        _ = await collectReply(bridgeB, message: "turn while grandchild active")

        let spawnsDuringGrandchild = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsDuringGrandchild.count, 1, "孙线程 A2 仍在运行时不得重启守护进程")

        // 放行孙线程 A2 完成，确认 bridgeA 回到空闲并按新代理配置重启守护进程。
        try? FileManager.default.removeItem(at: grandchildGate)
        for _ in 0..<100 where bridgeA.hasActiveTurn {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertFalse(bridgeA.hasActiveTurn, "A2 结束后 bridgeA 应回到空闲")
        _ = await collectReply(bridgeB, message: "after grandchild done")

        let spawnsAfterGrandchild = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawnsAfterGrandchild.count, 2, "孙线程 A2 结束后应应用新代理并重启守护进程")
    }

    /// 假内核暂停读 stdin 且写管道受背压阻塞时，关闭/休眠侧聊必须立刻返回不卡 UI，且后续恢复仍等待旧卸载完成。
    func testDetachReturnsImmediatelyWhenKernelPausesStdinAndResumeStillWaitsForUnload() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-paused-stdin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("paused-stdin-server.py")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let pauseGate = root.appendingPathComponent("pause.gate")
        let loadedDir = root.appendingPathComponent("loaded")
        try FileManager.default.createDirectory(at: loadedDir, withIntermediateDirectories: true)

        let serverScript = """
        #!/usr/bin/env python3
        import json, os, sys, time

        with open("\(spawnLog.path)", "a") as f:
            f.write(f"{os.getpid()}\\n")

        thread_seq = 0
        loaded_dir = "\(loadedDir.path)"
        pause_gate = "\(pauseGate.path)"
        rpc_log = "\(rpcLog.path)"

        while True:
            while os.path.exists(pause_gate):
                time.sleep(0.02)
            line = sys.stdin.readline()
            if not line:
                break
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method and method != "test/padding":
                with open(rpc_log, "a") as f:
                    f.write(json.dumps({"method": method, "threadId": params.get("threadId")}) + "\\n")
            if method == "initialize":
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                tid = f"thread-{thread_seq}"
                open(os.path.join(loaded_dir, tid), "w").close()
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": tid}}}) + "\\n")
            elif method == "thread/resume":
                tid = params.get("threadId", "")
                open(os.path.join(loaded_dir, tid), "w").close()
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": tid}}}) + "\\n")
            elif method == "thread/unsubscribe":
                tid = params.get("threadId", "")
                time.sleep(0.1)
                path = os.path.join(loaded_dir, tid)
                if os.path.exists(path):
                    os.remove(path)
                sys.stdout.write(json.dumps({"id": req_id, "result": {"status": "unsubscribed"}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                if not os.path.exists(os.path.join(loaded_dir, tid)):
                    sys.stdout.write(json.dumps({"id": req_id, "error": {"code": -32600, "message": f"thread not found: {tid}"}}) + "\\n")
                else:
                    sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": f"reply-{tid}"}}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let mainBridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let sideBridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        mainBridge.setSessionKey("main-key", role: .main)
        sideBridge.setSessionKey("side-key", role: .side)
        defer {
            try? FileManager.default.removeItem(at: pauseGate)
            sideBridge.shutdown()
            if let token = mainBridge.beginShutdown() { AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(mainBridge, message: "main init")
        _ = await collectReply(sideBridge, message: "side init")
        let sideTid = try XCTUnwrap(sideBridge.currentThreadID)
        let daemon = SharedAppServerDaemon.daemon(for: script)

        // 暂停假内核读 stdin 并灌满管道缓冲区（>64KB），让 writeLock 处于真实阻塞态。
        FileManager.default.createFile(atPath: pauseGate.path, contents: Data())
        try await Task.sleep(nanoseconds: 50_000_000)
        let blob = String(repeating: "x", count: 160_000)
        let writerBlocked = DispatchQueue.global(qos: .userInitiated)
        writerBlocked.async {
            daemon.notify("test/padding", ["blob": blob])
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        // 此时调用 sideBridge.shutdown() 必须立即返回（不等待 writeLock 或管道背压）。
        let detachStart = Date()
        sideBridge.shutdown()
        let detachElapsed = Date().timeIntervalSince(detachStart)
        XCTAssertLessThan(detachElapsed, 0.25, "暂停读取 stdin 时关闭侧聊不应阻塞调用线程，实际耗时 \(detachElapsed)s")

        // 立即触发唤醒发消息：必须受 pendingUnloads 栅栏保护，待恢复读取并完成旧卸载后才发 resume。
        sideBridge.prepareResume(id: sideTid)
        let wakeTask = Task { await self.collectReply(sideBridge, message: "wake after pause") }
        try await Task.sleep(nanoseconds: 150_000_000)
        try? FileManager.default.removeItem(at: pauseGate)

        let wakeReply = await wakeTask.value
        XCTAssertEqual(wakeReply, "reply-\(sideTid)", "放开 stdin 后唤醒必须等到旧卸载完成并成功续聊")

        let spawns = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawns.count, 1)

        let rpcLines = (try String(contentsOf: rpcLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        let unsubIdx = try XCTUnwrap(rpcLines.firstIndex {
            $0.contains("\"method\": \"thread/unsubscribe\"") && $0.contains("\"\(sideTid)\"")
        })
        let resumeIdx = try XCTUnwrap(rpcLines.firstIndex {
            $0.contains("\"method\": \"thread/resume\"") && $0.contains("\"\(sideTid)\"")
        })
        XCTAssertLessThan(unsubIdx, resumeIdx, "异步写出的 thread/unsubscribe 仍须严格先于 thread/resume")
    }

    /// 普通 `/fork` 必须透传当前模型、审批策略与沙箱设置，并在切到副本后卸载旧线程。
    func testForkThreadPreservesModelApprovalSandboxAndUnloadsPreviousThread() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-fork-params-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("fork-params-server.py")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let serverScript = """
        #!/usr/bin/env python3
        import json, sys

        rpc_log = "\(rpcLog.path)"
        thread_seq = 0
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method:
                with open(rpc_log, "a") as f:
                    f.write(json.dumps({"method": method, "params": params}) + "\\n")
            if method == "initialize":
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"thread-{thread_seq}"}}}) + "\\n")
            elif method == "thread/fork":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"fork-{thread_seq}", "path": "/tmp/fork.jsonl"}}}) + "\\n")
            elif method == "thread/unsubscribe":
                sys.stdout.write(json.dumps({"id": req_id, "result": {"status": "unsubscribed"}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": f"ok-{tid}"}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        var cfg = TestAppServer.config(binaryURL: script, root: root)
        cfg.model = "review-selected"
        cfg.permission = .ask
        let bridge = AppServerBridge(config: cfg)
        defer {
            if let token = bridge.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(bridge, message: "first turn")
        let oldTid = try XCTUnwrap(bridge.currentThreadID)

        let fork = try await bridge.forkThread()
        XCTAssertEqual(fork?.sourceID, oldTid)
        XCTAssertEqual(fork?.rollout.path, "/tmp/fork.jsonl")
        let forkedTid = try XCTUnwrap(bridge.currentThreadID)
        XCTAssertNotEqual(forkedTid, oldTid)

        let forkReply = await collectReply(bridge, message: "first fork turn")
        XCTAssertEqual(forkReply, "ok-\(forkedTid)")

        // 等异步旧线程卸载写出落盘
        try await Task.sleep(nanoseconds: 150_000_000)
        let entries = try String(contentsOf: rpcLog, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }

        let forkEntry = try XCTUnwrap(entries.first { ($0["method"] as? String) == "thread/fork" })
        let forkParams = try XCTUnwrap(forkEntry["params"] as? [String: Any])
        XCTAssertEqual(forkParams["model"] as? String, "review-selected")
        XCTAssertEqual(forkParams["approvalPolicy"] as? String, "untrusted")
        XCTAssertEqual(forkParams["sandbox"] as? String, "read-only")

        let unsubOld = entries.contains {
            ($0["method"] as? String) == "thread/unsubscribe"
                && (($0["params"] as? [String: Any])?["threadId"] as? String) == oldTid
                && (($0["params"] as? [String: Any])?["unload"] as? Bool) == true
        }
        XCTAssertTrue(unsubOld, "普通 /fork 切走旧线程后应发送旧线程 thread/unsubscribe(unload: true)")
    }

    /// 非 spawnAgent 协作事件不得把其他独立会话的线程登记为本会话子线程，确保 B 的消息与审批不被 A 劫持。
    func testNonSpawnCollabEventsDoNotHijackOtherSessionRouting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-nonspawn-routing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("nonspawn-server.py")
        let serverScript = """
        #!/usr/bin/env python3
        import json, sys

        thread_seq = 0
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"thread-{thread_seq}"}}}) + "\\n")
            elif method == "thread/unsubscribe":
                sys.stdout.write(json.dumps({"id": req_id, "result": {"status": "unsubscribed"}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                text = (params.get("input") or [{}])[0].get("text", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                if text.startswith("probe:"):
                    target = text.split(":", 1)[1]
                    # 模拟普通 sendInput 协作事件引用独立会话 B 的 threadId
                    sys.stdout.write(json.dumps({
                        "method": "item/completed",
                        "params": {
                            "threadId": tid,
                            "turnId": f"T-{req_id}",
                            "item": {
                                "type": "collabAgentToolCall",
                                "id": "c-send",
                                "tool": "sendInput",
                                "status": "completed",
                                "receiverThreadIds": [target],
                            },
                        },
                    }) + "\\n")
                sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": f"reply-{tid}"}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let bridgeA = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let bridgeB = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            bridgeA.shutdown()
            if let token = bridgeB.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(bridgeA, message: "init A")
        _ = await collectReply(bridgeB, message: "init B")
        let tidB = try XCTUnwrap(bridgeB.currentThreadID)

        _ = await collectReply(bridgeA, message: "probe:\(tidB)")
        XCTAssertFalse(bridgeA.hasActiveTurn, "非 spawnAgent 协作事件不得把 B 登记成 A 的活跃子线程")

        let replyB = await collectReply(bridgeB, message: "still B")
        XCTAssertEqual(replyB, "reply-\(tidB)", "B 的路由与对话不得被 A 的协作事件劫持")
    }

    /// 卸载返回错误时不得伪装成功：awaitShutdown 返回 false，唤醒与重配置均必须收到失败错误。
    func testUnloadErrorPropagatesToResumeReconfigureAndAwaitShutdown() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-unload-err-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("unload-err-server.py")
        let serverScript = """
        #!/usr/bin/env python3
        import json, sys, time

        thread_seq = 0
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"thread-{thread_seq}"}}}) + "\\n")
            elif method == "thread/unsubscribe":
                time.sleep(0.08)
                sys.stdout.write(json.dumps({"id": req_id, "error": {"code": -32603, "message": "thread shutdown timed out"}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": "ok"}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let keeper = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let side = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            side.shutdown()
            if let token = keeper.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        _ = await collectReply(keeper, message: "keep alive")
        _ = await collectReply(side, message: "side init")
        let sideTid = try XCTUnwrap(side.currentThreadID)

        // 1) 重配置遇到 thread/unsubscribe 失败时必须向上抛错，不再用 try? 吞掉。
        var newCfg = TestAppServer.config(binaryURL: script, root: root)
        newCfg.model = "new-model"
        do {
            try await side.reconfigure(with: newCfg)
            XCTFail("unload 失败时 reconfigure 不应静默成功")
        } catch {
            XCTAssertTrue("\(error)".contains("shutdown timed out"))
        }

        // 2) 卸载失败时 awaitShutdown 必须返回 false，快速 resumeThread 也必须收到卸载失败。
        let token = try XCTUnwrap(side.beginShutdown())
        let resumeTask = Task {
            try await side.resumeThread(id: sideTid)
        }
        let unloaded = AppServerBridge.awaitShutdown(token, grace: 2)
        XCTAssertFalse(unloaded, "内核返回卸载错误时 awaitShutdown 必须返回 false")
        do {
            try await resumeTask.value
            XCTFail("旧卸载失败时 resumeThread 必须感知错误而不是假装成功")
        } catch {
            XCTAssertTrue("\(error)".contains("shutdown timed out"))
        }
    }

    /// 握手中关闭、旧审批在重启后回包、旧进程退出通知与新进程重连交错，均须受代际与版本保护。
    func testCloseDuringHandshakeStaleApprovalAndStaleExitRespectGeneration() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-gen-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("gen-guard-server.py")
        let initGate = root.appendingPathComponent("init.gate")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let gen2Inbox = root.appendingPathComponent("gen2-stdin.log")
        let serverScript = """
        #!/usr/bin/env python3
        import json, os, sys, time

        spawn_log = "\(spawnLog.path)"
        with open(spawn_log, "a") as f:
            f.write(f"{os.getpid()}\\n")
        gen = sum(1 for _ in open(spawn_log))
        init_gate = "\(initGate.path)"
        gen2_inbox = "\(gen2Inbox.path)"
        thread_seq = 0

        for line in sys.stdin:
            if gen >= 2:
                with open(gen2_inbox, "a") as f:
                    f.write(line)
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                while os.path.exists(init_gate):
                    time.sleep(0.02)
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"g{gen}-t{thread_seq}"}}}) + "\\n")
            elif method == "thread/resume":
                tid = params.get("threadId", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": tid}}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                text = (params.get("input") or [{}])[0].get("text", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                if text == "need-approval":
                    sys.stdout.write(json.dumps({
                        "id": 777,
                        "method": "item/commandExecution/requestApproval",
                        "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": "cmd", "command": "echo hi"},
                    }) + "\\n")
                    sys.stdout.flush()
                    continue
                sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": f"ok-g{gen}"}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        // 1) 握手期间关闭会话：不得把已关闭的桥重新绑定到守护进程，也不得泄露租约。
        FileManager.default.createFile(atPath: initGate.path, contents: Data())
        let closingBridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        let startTask = Task { try await closingBridge.listMcpTools() }
        try await Task.sleep(nanoseconds: 80_000_000)
        closingBridge.shutdown()
        try? FileManager.default.removeItem(at: initGate)
        do {
            _ = try await startTask.value
            XCTFail("握手中已关闭的桥不应成功返回")
        } catch {
            XCTAssertTrue("\(error)".contains("已关闭"))
        }
        // 等释放最后租约后第 1 个守护进程自然退出。
        try await Task.sleep(nanoseconds: 250_000_000)

        // 2) 旧审批在守护进程重启后才点击确认：绝不能把 id=777 写进新进程 stdin。
        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            if let token = bridge.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        }
        let capturedApproval = Box<ApprovalRequest?>(nil)
        let stream = bridge.reply(to: "need-approval")
        let approvalTask = Task {
            for await ev in stream {
                if case .approval(let req) = ev {
                    capturedApproval.value = req
                    break
                }
            }
        }
        for _ in 0..<100 where capturedApproval.value == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let staleApproval = try XCTUnwrap(capturedApproval.value)
        approvalTask.cancel()

        // 关掉旧进程并起出新代际守护进程，再点旧审批卡片。
        if let token = bridge.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        let replyOnNewGen = await collectReply(bridge, message: "hello new gen")
        XCTAssertTrue(replyOnNewGen.hasPrefix("ok-g"))

        staleApproval.respond(approve: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        let gen2Input = (try? String(contentsOf: gen2Inbox, encoding: .utf8)) ?? ""
        XCTAssertFalse(gen2Input.contains("\"id\":777"), "旧代际审批回调不得写入新守护进程 stdin")

        // 3) 迟到的旧代际退出通知不得清掉已连上新代际的桥状态。
        bridge.handleDaemonExit(generation: 1)
        let replyAfterStaleExit = await collectReply(bridge, message: "still alive")
        XCTAssertTrue(replyAfterStaleExit.hasPrefix("ok-g"), "旧代际退出回调不得影响新代际会话")
    }

    /// reset 卸载旧线程、失败 resume 撤销临时归属、快子线程先于派生事件结束时不卡死环境重启；同时验证 job originator 桌面分类。
    func testResetFailedResumeAndFastChildTerminalCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-shared-cleanup-fastchild-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaults = UserDefaults.standard
        let originalCU = defaults.object(forKey: SettingsKeys.computerUseEnabled)
        defer {
            if let originalCU { defaults.set(originalCU, forKey: SettingsKeys.computerUseEnabled) }
            else { defaults.removeObject(forKey: SettingsKeys.computerUseEnabled) }
        }
        defaults.set(false, forKey: SettingsKeys.computerUseEnabled)

        let script = root.appendingPathComponent("cleanup-server.py")
        let rpcLog = root.appendingPathComponent("rpc.log")
        let spawnLog = root.appendingPathComponent("spawns.log")
        let serverScript = """
        #!/usr/bin/env python3
        import json, os, sys

        with open("\(spawnLog.path)", "a") as f:
            f.write(f"{os.getpid()}\\n")
        rpc_log = "\(rpcLog.path)"
        thread_seq = 0
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {}
            if method:
                with open(rpc_log, "a") as f:
                    f.write(json.dumps({"method": method, "threadId": params.get("threadId")}) + "\\n")
            if method == "initialize":
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            elif method == "thread/start":
                thread_seq += 1
                sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": f"thread-{thread_seq}"}}}) + "\\n")
            elif method == "thread/resume":
                tid = params.get("threadId", "")
                if tid == "broken-thread":
                    sys.stdout.write(json.dumps({"id": req_id, "error": {"code": -32600, "message": "no rollout"}}) + "\\n")
                else:
                    sys.stdout.write(json.dumps({"id": req_id, "result": {"thread": {"id": tid}}}) + "\\n")
            elif method == "thread/unsubscribe":
                sys.stdout.write(json.dumps({"id": req_id, "result": {"status": "unsubscribed"}}) + "\\n")
            elif method == "turn/start":
                tid = params.get("threadId", "")
                text = (params.get("input") or [{}])[0].get("text", "")
                sys.stdout.write(json.dumps({"id": req_id, "result": {"turn": {"id": f"T-{req_id}"}}}) + "\\n")
                if text == "fast-child":
                    # 子线程先于父线程的 collabAgentToolCall 就发出 turn/completed
                    sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": "fast-child-1", "turn": {"id": "FC-1"}}}) + "\\n")
                    sys.stdout.write(json.dumps({
                        "method": "item/completed",
                        "params": {
                            "threadId": tid,
                            "turnId": f"T-{req_id}",
                            "item": {
                                "type": "collabAgentToolCall",
                                "id": "c-fast",
                                "tool": "spawnAgent",
                                "status": "completed",
                                "receiverThreadIds": ["fast-child-1"],
                            },
                        },
                    }) + "\\n")
                sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": f"T-{req_id}", "itemId": f"m-{req_id}", "delta": f"ok-{tid}"}}) + "\\n")
                sys.stdout.write(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": f"T-{req_id}"}}}) + "\\n")
            elif req_id is not None:
                sys.stdout.write(json.dumps({"id": req_id, "result": {}}) + "\\n")
            sys.stdout.flush()
        """
        try serverScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let bridge = AppServerBridge(config: TestAppServer.config(binaryURL: script, root: root))
        defer {
            if let token = bridge.beginShutdown() { _ = AppServerBridge.awaitShutdown(token, grace: 5) }
        }

        // 1) 快子线程先完成再收到 spawnAgent 结果：bridge 应立即回到空闲并允许环境变更重启。
        _ = await collectReply(bridge, message: "fast-child")
        XCTAssertFalse(bridge.hasActiveTurn, "先完成的快子线程不应把父会话永久卡在活跃态")
        let firstTid = try XCTUnwrap(bridge.currentThreadID)

        defaults.set(true, forKey: SettingsKeys.computerUseEnabled)
        await SharedAppServerDaemon.daemon(for: script).restartIfEnvChanged()
        _ = await collectReply(bridge, message: "after env reload")
        let spawns = (try String(contentsOf: spawnLog, encoding: .utf8))
            .split(whereSeparator: \.isNewline)
        XCTAssertEqual(spawns.count, 2, "快子线程已完成后，环境变更应能正常重启守护进程")

        // 2) reset() 应向共享守护进程异步卸载旧线程。
        let tidBeforeReset = try XCTUnwrap(bridge.currentThreadID)
        XCTAssertEqual(tidBeforeReset, firstTid)
        bridge.reset()
        try await Task.sleep(nanoseconds: 150_000_000)
        let rpcText = try String(contentsOf: rpcLog, encoding: .utf8)
        XCTAssertTrue(rpcText.contains("\"method\": \"thread/unsubscribe\"") && rpcText.contains(tidBeforeReset),
                      "reset() 后应卸载旧线程，释放共享守护进程上的订阅")

        // 3) resumeThread 抛错时应撤销临时路由登记。
        do {
            try await bridge.resumeThread(id: "broken-thread")
            XCTFail("损坏线程 resume 应抛错")
        } catch {
            XCTAssertTrue("\(error)".contains("no rollout"))
        }
        XCTAssertNil(bridge.currentThreadID)

        // 4) 桌面端 SessionStore 能按 wai-island-job 识别定时任务落盘记录。
        let sessionsDir = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let jobRollout = sessionsDir.appendingPathComponent("rollout-2026-12-08T00-00-00-job-1.jsonl")
        let header = #"{"timestamp":"2026-12-08T00:00:00Z","type":"session_meta","payload":{"id":"job-1","timestamp":"2026-12-08T00:00:00Z","cwd":"/tmp","originator":"wai-island-job","cli_version":"0.1.0","source":"exec"}}"#
        let userMsg = #"{"timestamp":"2026-12-08T00:00:01Z","type":"event_msg","payload":{"type":"user_message","message":"run job"}}"#
        try (header + "\n" + userMsg + "\n").write(to: jobRollout, atomically: true, encoding: .utf8)
        let summaries = SessionStore.list(roots: [sessionsDir], threadTitles: [:])
        let summary = try XCTUnwrap(summaries.first { $0.id == "job-1" })
        XCTAssertTrue(summary.isJobRun, "桌面端必须按 originator == wai-island-job 将定时任务落盘归类为 job")
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
