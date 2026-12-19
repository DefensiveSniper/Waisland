import XCTest
@testable import Waisland

/// waisland 自家 MCP 工具面的审批注解回归。
/// 内核对**没有 annotations** 的工具按破坏性兜底（mcp_tool_call.rs
/// `requires_mcp_tool_approval`），所以漏标一个工具 = 它在 Ask/Auto 档下每次都弹卡。
@MainActor
final class McpToolAnnotationsTests: XCTestCase {

    private func annotations(_ name: String) -> [String: Any]? {
        EventKitHTTPServer.mcpTools()
            .first { $0["name"] as? String == name }?["annotations"] as? [String: Any]
    }

    func testEveryToolIsClassified() {
        let unannotated = EventKitHTTPServer.mcpTools()
            .filter { $0["annotations"] == nil }
            .compactMap { $0["name"] as? String }
        XCTAssertTrue(unannotated.isEmpty,
                      "未登记注解的工具会退回「每次都问」：\(unannotated)")
    }

    func testReadOnlyToolsNeverPrompt() {
        for name in ["list_calendars", "list_events", "list_reminders"] {
            XCTAssertEqual(annotations(name)?["readOnlyHint"] as? Bool, true, name)
        }
    }

    func testSafeWritesNeedBothHintsToSkipPrompt() {
        for name in ["add_reminder", "add_event", "wiki_submit"] {
            XCTAssertEqual(annotations(name)?["destructiveHint"] as? Bool, false, name)
            // 内核判定是 destructiveHint || openWorldHint，缺 openWorldHint 仍会弹卡。
            XCTAssertEqual(annotations(name)?["openWorldHint"] as? Bool, false, name)
        }
    }

    func testDestructiveToolsKeepPrompting() {
        for name in ["update_event", "delete_event", "update_reminder",
                     "complete_reminders", "delete_reminders"] {
            XCTAssertEqual(annotations(name)?["destructiveHint"] as? Bool, true, name)
        }
    }

    /// 日历与提醒的工具面由 EventKitTools 提供,岛内 /mcp 必须一个不落地暴露出来。
    func testEventKitToolsAreExposed() {
        let names = Set(EventKitHTTPServer.mcpTools().compactMap { $0["name"] as? String })
        let ek = EventKitTools.definitions.compactMap { $0["name"] as? String }
        XCTAssertEqual(ek.count, 10)
        XCTAssertTrue(Set(ek).isSubset(of: names))
    }

    /// 日历与提醒的工具描述只引导 EventKit 能力,不引导模型操作 App 界面。
    func testEventKitToolsNeverPointToComputerUse() {
        for tool in EventKitTools.definitions {
            let desc = tool["description"] as? String ?? ""
            XCTAssertFalse(desc.contains("computer"), tool["name"] as? String ?? "")
        }
    }

    /// /mcp/wiki 给同机其他智能体用:只能看到知识库三件套,且都带注解。
    func testWikiEndpointExposesOnlyWikiTools() {
        let tools = EventKitHTTPServer.mcpTools(wikiOnly: true)
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, EventKitHTTPServer.wikiToolNames)
        XCTAssertTrue(tools.allSatisfy { $0["annotations"] != nil })
        XCTAssertEqual(annotations("wiki_search")?["readOnlyHint"] as? Bool, true)
        XCTAssertEqual(annotations("wiki_read")?["readOnlyHint"] as? Bool, true)
        XCTAssertEqual(annotations("wiki_submit")?["destructiveHint"] as? Bool, false)
    }

    /// 记忆、技能、定时任务、侧聊查阅与会话记忆已迁进内核,岛内 MCP 不能再出同名工具,否则模型会看到两份。
    func testMigratedToolsAreNotExposed() {
        let names = Set(EventKitHTTPServer.mcpTools().compactMap { $0["name"] as? String })
        let migrated = Set<String>(["remember", "recall", "memory_history", "wiki_status",
                                     "teach_mode", "save_skill", "note_skill_run", "skill_revise",
                                     "jobs_add", "jobs_list", "jobs_update", "jobs_remove", "jobs_run",
                                     "list_sidechats", "read_sidechat",
                                     "session_memory_read", "session_memory_note", "session_memory_organize"])
        XCTAssertTrue(names.isDisjoint(with: migrated), "\(names.intersection(migrated))")
        XCTAssertEqual(names.count, 24)
    }

    /// 内核出的工具审批在内核,不能从端口直接调;列出来的照常能调。
    func testHTTPOnlyCallsListedTools() {
        let listed = EventKitHTTPServer.mcpTools().compactMap { $0["name"] as? String }
        XCTAssertTrue(listed.allSatisfy { EventKitHTTPServer.isCallableOverHTTP($0) })
        for name in ["browser_tabs", "browser_click", "credential_request", "credential_use_confirm", "ticket_open",
                     "space_inspect", "jobs_run", "list_sidechats", "read_sidechat", "terminal_run", ""] {
            XCTAssertFalse(EventKitHTTPServer.isCallableOverHTTP(name), name)
            XCTAssertFalse(EventKitHTTPServer.isCallableOverHTTP(name, wikiOnly: true), name)
        }
        XCTAssertTrue(EventKitHTTPServer.isCallableOverHTTP("wiki_search", wikiOnly: true))
        XCTAssertFalse(EventKitHTTPServer.isCallableOverHTTP("delete_event", wikiOnly: true))
    }

    /// 网页也能往本机端口发请求:带 Origin、跨站的 Sec-Fetch-Site、Host 不是本机的一律拒绝。
    func testRequestsFromWebPagesAreRefused() {
        func refused(_ lines: String...) -> Bool {
            let header = (["POST /mcp HTTP/1.1"] + lines).joined(separator: "\r\n")
            return EventKitHTTPServer.refusal(header: header, port: 8731) != nil
        }
        for host in ["127.0.0.1:8731", "localhost:8731", "LOCALHOST:8731", "[::1]:8731"] {
            XCTAssertFalse(refused("Host: \(host)"), host)
        }
        XCTAssertFalse(refused("host:127.0.0.1:8731", "Sec-Fetch-Mode: cors"), "Node 的 fetch 会带 Sec-Fetch-Mode")
        XCTAssertFalse(refused("Host: 127.0.0.1:8731", "Sec-Fetch-Site: none"), "地址栏直接打开")

        XCTAssertTrue(refused("Host: 127.0.0.1:8731", "Origin: https://evil.example"))
        XCTAssertTrue(refused("Host: 127.0.0.1:8731", "ORIGIN: null"))
        XCTAssertTrue(refused("Host: 127.0.0.1:8731", "Sec-Fetch-Site: cross-site"))
        XCTAssertTrue(refused("Host: evil.example:8731"))
        XCTAssertTrue(refused("Host: 127.0.0.1:8731.evil.example"))
        XCTAssertTrue(refused("Host: 127.0.0.1:9999"))
        XCTAssertTrue(refused("Host: 127.0.0.1:8731", "Host: evil.example"))
        XCTAssertTrue(refused(), "没有 Host")
    }

    /// 端口按连接认对端进程:自己开的连接认得出,端口或进程对不上的不认。
    func testPeerIsFoundByItsConnection() throws {
        func bound(_ fd: Int32) -> UInt16 {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            return UInt16(bigEndian: addr.sin_port)
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        func withAddress(_ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        let server = socket(AF_INET, SOCK_STREAM, 0), client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server); close(client) }
        XCTAssertEqual(withAddress { Darwin.bind(server, $0, $1) }, 0)
        XCTAssertEqual(listen(server, 1), 0)
        addr.sin_port = bound(server).bigEndian
        XCTAssertEqual(withAddress { Darwin.connect(client, $0, $1) }, 0)

        let peer = bound(client), port = bound(server)
        XCTAssertTrue(KernelPeers.owns(pid: getpid(), localPort: peer, remotePort: port))
        XCTAssertFalse(KernelPeers.owns(pid: getpid(), localPort: peer, remotePort: port &+ 1))
        XCTAssertFalse(KernelPeers.owns(pid: getppid(), localPort: peer, remotePort: port))
        XCTAssertFalse(KernelPeers.isKernel(peerPort: peer, serverPort: port), "没登记过的进程不是内核")
    }

    func testIslandToolFeaturesFollowTheSessionLane() {
        let shared = ["island_memory", "island_skills", "island_jobs", "island_sidechats"]
        let common = ["island_credentials", "island_browser", "island_spaces"]
        // 只有主会话开工单;bot 不管定时任务,带汇报工具;主会话与侧聊带内置终端;通知轮开口的 tell_user 给 bot 以外的车道。
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: "main"),
                       shared + ["island_tickets", "island_terminal", "island_notify"] + common)
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: "side"),
                       shared + ["island_session_memory", "island_terminal", "island_notify"] + common)
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: "bot"),
                       ["island_memory", "island_skills", "island_session_memory", "island_bot"]
                       + common)
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: "job"), Array(shared.dropLast()) + ["island_notify"] + common,
                       "定时任务的运行不开工单,也没有会话记忆和终端")
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: "research"),
                       ["island_memory", "island_skills", "island_sidechats", "island_session_memory",
                        "island_terminal", "island_notify"] + common)
        XCTAssertEqual(AppServerBridge.islandToolFeatures(lane: nil), [])
    }

    func testIslandToolPolicy() throws {
        let policy = try XCTUnwrap(IslandToolPolicy.shared)
        let names = policy.tools.values.flatMap { $0 }
        XCTAssertEqual(names.count, Set(names).count)
        XCTAssertTrue(policy.permits("read_session_reference", role: .main, child: false, signal: false))
        XCTAssertFalse(policy.permits("read_session_reference", role: .side, child: false, signal: false))
        XCTAssertFalse(policy.permits("ticket_open", role: .main, child: true, signal: false))
        XCTAssertFalse(policy.permits("ticket_report", role: .bot, child: true, signal: false))
        XCTAssertFalse(policy.permits("jobs_run", role: .job, child: false, signal: false))
        XCTAssertTrue(policy.permits("jobs_update", role: .job, child: false, signal: false))
        XCTAssertFalse(policy.permits("read_sidechat", role: .job, child: false, signal: false))
        XCTAssertFalse(policy.permits("jobs_add", role: .main, child: false, signal: true))
        XCTAssertTrue(policy.permits("tell_user", role: .main, child: false, signal: true))
        XCTAssertEqual(PermissionMode(rawValue: "auto")?.label, "Execut")
    }
}
