import XCTest
@testable import Waisland

/// 审批卡数据层回归：三类 `*/requestApproval` 的种类归属与正文提炼。
/// 卡上曾一律显示 `(an action)`——文件改动与权限升级的 params 里没有 `command`
/// 字段，正文必须另行提炼（见 docs/island-approval-card-gaps.md）。
final class ApprovalRequestTests: XCTestCase {

    // MARK: - 方法名 → 审批种类

    func testApprovalKindFromMethod() {
        XCTAssertEqual(AppServerBridge.approvalKind(forMethod: "item/commandExecution/requestApproval"), .command)
        XCTAssertEqual(AppServerBridge.approvalKind(forMethod: "item/fileChange/requestApproval"), .fileChange)
        XCTAssertEqual(AppServerBridge.approvalKind(forMethod: "item/permissions/requestApproval"), .permissions)
        XCTAssertEqual(AppServerBridge.approvalKind(forMethod: "mcpServer/elicitation/request"), .command,
                       "未知方法按命令类兜底，正文仍取 params.command")
    }

    // MARK: - 文件改动正文

    func testFileChangeBodyListsFilesWithDiffStat() {
        let changes: [[String: Any]] = [
            ["path": "/w/repo/README.md", "kind": ["type": "update"],
             "diff": "--- a/README.md\n+++ b/README.md\n-old\n+new\n+extra"],
            ["path": "/w/repo/new.swift", "kind": ["type": "add"], "diff": "+++ b/new.swift\n+line"],
            ["path": "/w/repo/gone.txt", "kind": ["type": "delete"], "diff": "--- a/gone.txt\n-line"],
        ]
        let body = AppServerBridge.fileChangeApprovalBody(changes, cwd: "/w/repo")
        XCTAssertEqual(body, """
        修改 README.md  +2 −1
        新建 new.swift  +1 −0
        删除 gone.txt  +0 −1
        """, "工作目录内显示相对路径，±行数不计 +++/--- 文件头")
    }

    func testFileChangeBodyCapsAtFourFilesAndReportsTotal() {
        let changes = (1...7).map { i -> [String: Any] in
            ["path": "/w/repo/f\(i).txt", "kind": ["type": "update"], "diff": ""]
        }
        let lines = (AppServerBridge.fileChangeApprovalBody(changes, cwd: "/w/repo") ?? "")
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines.last, "…共 7 个文件")
    }

    func testFileChangeBodyIsNilWhenNoChanges() {
        XCTAssertNil(AppServerBridge.fileChangeApprovalBody([]),
                     "无明细时返回 nil，调用方另行给出「未收到改动明细」")
    }

    // MARK: - 权限升级正文

    func testPermissionsBodyRendersEntriesAndNetwork() {
        let permissions: [String: Any] = [
            "fileSystem": ["entries": [
                ["path": ["type": "path", "path": "/w/repo/logs"], "access": "read"],
                ["path": ["type": "glob_pattern", "pattern": "/w/repo/**/*.log"], "access": "write"],
            ]],
            "network": ["enabled": true],
        ]
        XCTAssertEqual(AppServerBridge.permissionsApprovalBody(permissions, cwd: "/w/repo"), """
        读取 logs
        写入 **/*.log
        联网访问
        """)
    }

    func testPermissionsBodyAcceptsLegacyReadWriteArrays() {
        let permissions: [String: Any] = [
            "fileSystem": ["read": ["/w/repo/a"], "write": ["/w/repo/b"]],
            "network": ["enabled": false],
        ]
        XCTAssertEqual(AppServerBridge.permissionsApprovalBody(permissions, cwd: "/w/repo"),
                       "读取 a\n写入 b", "network.enabled=false 不算一项权限")
    }

    func testPermissionsBodyFallsBackWhenProfileEmpty() {
        XCTAssertEqual(AppServerBridge.permissionsApprovalBody(nil, cwd: nil), "(未说明具体权限)")
    }

    // MARK: - MCP 工具调用征询

    func testMcpBodyListsToolParams() {
        let meta: [String: Any] = [
            "tool_title": "remember",
            "tool_params_display": [
                ["name": "content", "display_name": "content", "value": "用户偏好中文回复"],
                ["name": "confidence", "display_name": "confidence", "value": 0.9],
            ],
        ]
        XCTAssertEqual(AppServerBridge.mcpToolLabel(meta: meta), "remember")
        XCTAssertEqual(AppServerBridge.mcpApprovalBody(meta: meta, message: "Allow …?"),
                       "content：用户偏好中文回复\nconfidence：0.9",
                       "有入参时不再显示那句英文，直接列参数")
    }

    func testMcpBodyFallsBackToMessageAndAppendsURL() {
        XCTAssertNil(AppServerBridge.mcpToolLabel(meta: ["tool_title": ""]), "空串不算工具名")
        XCTAssertEqual(
            AppServerBridge.mcpApprovalBody(meta: nil, message: "打开授权页面完成登录",
                                            url: "https://example.com/oauth"),
            "打开授权页面完成登录\nhttps://example.com/oauth",
            "url 模式必须显示目标地址")
    }

    func testMcpBodyReadsRawParamsAndTruncates() {
        let long = String(repeating: "长", count: 80)
        let meta: [String: Any] = ["tool_params": ["b": 2, "a": long]]
        let lines = AppServerBridge.mcpApprovalBody(meta: meta, message: "x").split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("a："), "无 display 形状时按键名排序")
        XCTAssertTrue(lines[0].hasSuffix("…"), "过长的值要截断")
        XCTAssertEqual(lines[1], "b：2")
    }

    // MARK: - 卡片承载

    func testRequestCarriesKindAndReason() {
        var decided: Bool?
        let req = ApprovalRequest(kind: .permissions, command: "读取 ~/Library/Logs",
                                  cwd: nil, reason: "查看崩溃日志") { decided = $0 }
        XCTAssertEqual(req.kind, .permissions)
        XCTAssertEqual(req.reason, "查看崩溃日志")
        req.respond(approve: true)
        req.respond(approve: false)   // 二次应答必须被忽略
        XCTAssertEqual(decided, true)
    }
}
