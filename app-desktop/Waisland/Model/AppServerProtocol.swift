import Foundation

enum RPCMethod: String, CaseIterable {
    case error = "error"
    case initialize = "initialize"
    case initialized = "initialized"
    case islandToolCall = "island/tool/call"
    case itemAgentMessageDelta = "item/agentMessage/delta"
    case itemCommandExecutionRequestApproval = "item/commandExecution/requestApproval"
    case itemCompleted = "item/completed"
    case itemFileChangeRequestApproval = "item/fileChange/requestApproval"
    case itemPermissionsRequestApproval = "item/permissions/requestApproval"
    case itemStarted = "item/started"
    case itemToolRequestUserInput = "item/tool/requestUserInput"
    case mcpServerElicitationRequest = "mcpServer/elicitation/request"
    case mcpServerStatusList = "mcpServerStatus/list"
    case rawResponseItemCompleted = "rawResponseItem/completed"
    case threadBackgroundTerminalsStop = "thread/backgroundTerminals/stop"
    case threadClosed = "thread/closed"
    case threadCompactStart = "thread/compact/start"
    case threadFork = "thread/fork"
    case threadGoalClear = "thread/goal/clear"
    case threadGoalGet = "thread/goal/get"
    case threadGoalSet = "thread/goal/set"
    case threadInjectItems = "thread/inject_items"
    case threadMemoryModeSet = "thread/memoryMode/set"
    case threadNameSet = "thread/name/set"
    case threadResume = "thread/resume"
    case threadRollback = "thread/rollback"
    case threadStart = "thread/start"
    case threadStarted = "thread/started"
    case threadTokenUsageUpdated = "thread/tokenUsage/updated"
    case threadUnsubscribe = "thread/unsubscribe"
    case turnCompleted = "turn/completed"
    case turnInterrupt = "turn/interrupt"
    case turnStart = "turn/start"
    case turnStarted = "turn/started"
    case turnSteer = "turn/steer"
}

enum TurnTermination: Equatable {
    case completed, interrupted, failed(String)

    init(_ params: [String: Any]) {
        let turn = params["turn"] as? [String: Any]
        switch turn?["status"] as? String {
        case "interrupted": self = .interrupted
        case "failed":
            let error = turn?["error"] as? [String: Any]
            let message = error?["message"] as? String ?? "回合失败"
            let details = error?["additionalDetails"] as? String
            self = .failed(details.map { message + "\n" + $0 } ?? message)
        case "completed", nil: self = .completed
        default: self = .failed("内核返回了无效的回合结束状态")
        }
    }
}

// 请求绑定发起进程和回合。卡片晚于会话关闭时只向原进程发送取消。
final class ServerCall: @unchecked Sendable {
    private weak var bridge: AppServerBridge?
    private weak var daemon: SharedAppServerDaemon?
    private let lock = NSLock()
    private var sent = false
    private let id: Int
    let method: String
    let item: String?
    let thread: String?
    let turn: String?
    let generation: UInt64
    let epoch: UInt64

    init(bridge: AppServerBridge, id: Int, method: String, params: [String: Any],
         generation: UInt64, epoch: UInt64) {
        self.bridge = bridge
        daemon = bridge.withLock { bridge.attachedDaemon }
        self.id = id
        self.method = method
        item = params["itemId"] as? String
        thread = params["threadId"] as? String
        turn = params["turnId"] as? String
        self.generation = generation
        self.epoch = epoch
    }

    var current: Bool {
        guard let bridge, let thread, !thread.isEmpty else { return false }
        if method != RPCMethod.mcpServerElicitationRequest.rawValue {
            guard let turn, !turn.isEmpty else { return false }
            if method != RPCMethod.islandToolCall.rawValue {
                guard let item, !item.isEmpty else { return false }
            }
        }
        return bridge.withLock {
            guard bridge.daemonGeneration == generation, bridge.threadEpoch == epoch,
                  bridge.attachedDaemon === daemon else { return false }
            if thread != bridge.threadID {
                guard let child = bridge.childTurns[thread] else { return false }
                return turn == nil || turn == child.id
            }
            guard let turn else { return true }
            return !turn.isEmpty && bridge.activeTurn != nil && !bridge.endedTurnIDs.contains(turn)
                && (bridge.activeTurnID == nil || bridge.activeTurnID == turn)
        }
    }

    func cancel() { reply(nil) }

    @discardableResult
    func reply(_ result: [String: Any]?) -> Bool {
        let first = lock.withLock {
            guard !sent else { return false }
            sent = true
            return true
        }
        guard first else { return false }
        guard let result, current else {
            daemon?.writeMessage(Self.cancel(id, method), expectedGeneration: generation)
            return false
        }
        return daemon?.writeMessage(["id": id, "result": result], expectedGeneration: generation) == true
    }

    static func approval(_ kind: ApprovalRequest.Kind, _ requested: [String: Any]?, _ approve: Bool) -> [String: Any] {
        if kind == .permissions {
            return ["permissions": approve ? (requested ?? [:]) : [:], "scope": "turn"]
        }
        return ["decision": approve ? "accept" : "cancel"]
    }

    static func answers(_ values: [String: [String]]) -> [String: Any] {
        ["answers": values.mapValues { ["answers": $0] }]
    }

    static func elicitation(_ action: String) -> [String: Any] {
        let content: Any = action == "accept" ? [String: Any]() as Any : NSNull()
        return ["action": action, "content": content, "_meta": NSNull()]
    }

    static func tool(_ message: String, _ ok: Bool) -> [String: Any] {
        ["contentItems": [["type": "inputText", "text": message]], "success": ok]
    }

    static func cancel(_ id: Int, _ method: String) -> [String: Any] {
        let result: [String: Any]
        switch RPCMethod(rawValue: method) {
        case .itemToolRequestUserInput: result = answers([:])
        case .mcpServerElicitationRequest: result = elicitation("cancel")
        case .islandToolCall: result = tool("会话已关闭或请求已失效", false)
        default:
            guard let kind = AppServerBridge.approvalKind(forMethod: method) else {
                return ["id": id, "error": ["code": -32601, "message": "method not found"]]
            }
            result = approval(kind, nil, false)
        }
        return ["id": id, "result": result]
    }
}

struct AgentDelta {
    let itemID: String
    let text: String

    init?(_ params: [String: Any]) {
        guard let id = (params["itemId"] ?? params["item_id"]) as? String, !id.isEmpty,
              let delta = params["delta"] as? String else { return nil }
        itemID = id
        text = delta
    }
}

struct ContextUsage {
    let threadID: String
    let active: Int
    let window: Int?

    init?(_ params: [String: Any]) {
        guard let id = params["threadId"] as? String,
              let usage = params["tokenUsage"] as? [String: Any],
              let last = usage["last"] as? [String: Any],
              let tokens = last["totalTokens"] as? Int, tokens >= 0 else { return nil }
        threadID = id
        active = tokens
        window = usage["modelContextWindow"] as? Int
    }
}

struct EventIdentity {
    let thread: String?
    let turn: String?

    init(_ params: [String: Any]) {
        thread = (params["threadId"] as? String) ?? ((params["thread"] as? [String: Any])?["id"] as? String)
        turn = (params["turnId"] as? String) ?? ((params["turn"] as? [String: Any])?["id"] as? String)
    }
}

struct IslandInvocation {
    let tool: String
    let arguments: [String: Any]

    init?(_ params: [String: Any]) {
        guard let name = params["tool"] as? String, !name.isEmpty,
              let args = params["arguments"] as? [String: Any],
              let callID = params["callId"] as? String, !callID.isEmpty else { return nil }
        if let hosts = args["credential_hosts"] {
            guard name == "browser_fill", hosts is [String] else { return nil }
        }
        tool = name
        arguments = args
    }
}
