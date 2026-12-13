import Foundation

public struct BridgeTranscriptEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let role: String
    public var text: String
    public var truncated: Bool
    public let createdAtMs: Int64
    public var isStreaming: Bool

    public init(
        id: UUID = UUID(),
        role: String,
        text: String,
        truncated: Bool = false,
        createdAtMs: Int64,
        isStreaming: Bool = false
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.truncated = truncated
        self.createdAtMs = createdAtMs
        self.isStreaming = isStreaming
    }
}

public struct BridgeTargetTranscript: Equatable, Sendable {
    public var messages: [BridgeTranscriptEntry] = []
    public var steps: [BridgeStepDTO] = []
    public var activityText: String?
    public var lockActivityText: String?
    public var phase: String = "idle"
    public var lastError: String?
    public var activeAssistantMessageID: UUID?
    /// 当前轮次内各内核段（segmentId）对应的气泡 ID，既支持原地追流也保证重复封板幂等。
    public var activeSegmentEntryIDs: [String: UUID] = [:]

    public init() {}
}

/// 按 targetId 维护对话记录、工具步骤与活动状态，支持按内核段落分泡流式更新与去重。
public struct BridgeTranscriptReducer: Equatable, Sendable {
    public static let maxMessagesPerTarget = 80

    public private(set) var targets: [String: BridgeTargetTranscript] = [:]

    public init() {}

    public func transcript(for targetId: String) -> BridgeTargetTranscript {
        targets[targetId] ?? BridgeTargetTranscript()
    }

    public mutating func appendOptimisticUserMessage(targetId: String, text: String, nowMs: Int64) {
        var bucket = targets[targetId] ?? BridgeTargetTranscript()
        bucket.messages.append(BridgeTranscriptEntry(role: "user", text: text, createdAtMs: nowMs))
        trim(&bucket.messages)
        targets[targetId] = bucket
    }

    public mutating func apply(_ event: IslandEvent) {
        switch event {
        case .history(let targetId, let history):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            bucket.activeAssistantMessageID = nil
            bucket.activeSegmentEntryIDs.removeAll()
            bucket.messages = history.map { item in
                let entry = BridgeTranscriptEntry(role: item.role, text: item.text, createdAtMs: item.createdAtMs)
                if let segID = item.segmentId {
                    bucket.activeSegmentEntryIDs[segID] = entry.id
                    bucket.activeAssistantMessageID = entry.id
                }
                return entry
            }
            trim(&bucket.messages)
            targets[targetId] = bucket

        case .userText(let targetId, let text, let createdAtMs):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            if let last = bucket.messages.last, last.role == "user", last.text == text {
                targets[targetId] = bucket
                return
            }
            bucket.messages.append(BridgeTranscriptEntry(role: "user", text: text, createdAtMs: createdAtMs))
            trim(&bucket.messages)
            targets[targetId] = bucket

        case .assistantText(let targetId, let text, let truncated, let createdAtMs, let segmentId, let sealed):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            if let segmentId {
                if let existingID = bucket.activeSegmentEntryIDs[segmentId],
                   let idx = bucket.messages.firstIndex(where: { $0.id == existingID }) {
                    bucket.messages[idx].text = text
                    bucket.messages[idx].truncated = truncated
                    bucket.messages[idx].isStreaming = !sealed
                } else {
                    let entry = BridgeTranscriptEntry(
                        role: "assistant",
                        text: text,
                        truncated: truncated,
                        createdAtMs: createdAtMs,
                        isStreaming: !sealed
                    )
                    bucket.messages.append(entry)
                    bucket.activeSegmentEntryIDs[segmentId] = entry.id
                    bucket.activeAssistantMessageID = entry.id
                }
            } else if let activeID = bucket.activeAssistantMessageID,
                      let idx = bucket.messages.firstIndex(where: { $0.id == activeID }) {
                bucket.messages[idx].text = text
                bucket.messages[idx].truncated = truncated
                bucket.messages[idx].isStreaming = !sealed
            } else {
                let entry = BridgeTranscriptEntry(
                    role: "assistant",
                    text: text,
                    truncated: truncated,
                    createdAtMs: createdAtMs,
                    isStreaming: !sealed
                )
                bucket.messages.append(entry)
                bucket.activeAssistantMessageID = entry.id
            }
            trim(&bucket.messages)
            targets[targetId] = bucket

        case .activity(let targetId, _, let phase, let text, let lockText):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            bucket.phase = phase
            bucket.activityText = text
            bucket.lockActivityText = lockText
            targets[targetId] = bucket

        case .step(let targetId, let step):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            if let idx = bucket.steps.firstIndex(where: { $0.id == step.id }) {
                bucket.steps[idx] = step
            } else {
                bucket.steps.append(step)
            }
            targets[targetId] = bucket

        case .turnEnded(let targetId, let error):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            bucket.phase = "idle"
            bucket.activityText = nil
            bucket.lockActivityText = nil
            bucket.lastError = error
            bucket.activeAssistantMessageID = nil
            bucket.activeSegmentEntryIDs.removeAll()
            for idx in bucket.messages.indices where bucket.messages[idx].isStreaming {
                bucket.messages[idx].isStreaming = false
            }
            bucket.steps.removeAll()
            targets[targetId] = bucket

        case .userMessageRejected(let targetId, let reason):
            var bucket = targets[targetId] ?? BridgeTargetTranscript()
            bucket.lastError = reason
            targets[targetId] = bucket

        default:
            break
        }
    }

    private func trim(_ messages: inout [BridgeTranscriptEntry]) {
        if messages.count > Self.maxMessagesPerTarget {
            messages.removeFirst(messages.count - Self.maxMessagesPerTarget)
        }
    }
}
