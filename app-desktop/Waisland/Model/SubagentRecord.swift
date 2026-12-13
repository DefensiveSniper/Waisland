import Foundation

/// 本会话派出的一个子智能体(spawn_agent 出的子线程)的全部运行状态。
/// 会话区里「派出子智能体」那一步、输入框顶部的任务卡和详情窗都读它。
struct SubagentRecord: Identifiable, Equatable {
    enum State: Equatable {
        case running
        case waiting      // 等用户确认或回答
        case done
        case failed
        case stopped      // 用户叫停,或内核进程没了

        var isActive: Bool { self == .running || self == .waiting }
    }

    /// 子线程 id。
    let id: String
    var prompt: String?
    var model: String?
    var effort: String?
    /// 内核给的线程名或昵称,任务原文缺席时才用。
    var kernelTitle: String?
    /// 会话区里派出它的那一步,以及那一步所在的消息。
    var spawnStepID: String?
    var messageID: UUID?
    var state: State = .running
    var startedAt = Date()
    var endedAt: Date?
    /// 它做过的每一步(同 id 覆盖)。
    var steps: [AgentStep] = []
    /// 此刻在做什么(实时状态文字)。
    var current: String?
    var result: String?
    var failure: String?
    var turnID: String?
    /// 工单行的步数;内核子智能体按 steps.count 算。
    var externalStepCount: Int?

    /// 工单投影来的行,id 是这个前缀加工单 id。
    static let ticketPrefix = "ticket:"
    var ticketID: String? { id.hasPrefix(Self.ticketPrefix) ? String(id.dropFirst(Self.ticketPrefix.count)) : nil }
    var isTicket: Bool { ticketID != nil }

    var name: String {
        if let prompt, !prompt.isEmpty { return Self.name(forPrompt: prompt) }
        if let kernelTitle, !kernelTitle.isEmpty { return kernelTitle }
        return "子智能体"
    }

    /// 任务原文的第一句当名字:截到第一个句号或换行,过长再截断。
    static func name(forPrompt prompt: String) -> String {
        let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        let stops: Set<Character> = ["。", "；", ";", "！", "？", "!", "?"]
        var sentence = firstLine
        if let cut = firstLine.firstIndex(where: { stops.contains($0) }) {
            sentence = String(firstLine[..<cut])
        }
        sentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        if sentence.isEmpty { sentence = firstLine.trimmingCharacters(in: .whitespacesAndNewlines) }
        return sentence.count > 32 ? String(sentence.prefix(32)) + "…" : sentence
    }

    /// 派出那一步的行标题。
    static func title(forPrompt prompt: String?) -> String {
        guard let prompt, !prompt.isEmpty else { return "子智能体" }
        return "子智能体：" + name(forPrompt: prompt)
    }

    /// 一行说明它此刻的情况:运行中=在做什么,结束=结果第一行或原因。
    var statusLine: String {
        switch state {
        case .running: return current.map { "正在" + Self.stripEllipsis($0) } ?? "正在启动"
        case .waiting: return "等你确认"
        case .done:    return result.map(Self.firstLine) ?? "已完成"
        case .failed:  return failure.map(Self.firstLine) ?? "运行失败"
        case .stopped: return failure ?? "已停止"
        }
    }

    /// 已用时长(结束则定格)。
    func elapsed(now: Date = Date()) -> TimeInterval {
        (endedAt ?? now).timeIntervalSince(startedAt)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }

    /// 「思考中…」「回复中…」前面要接「正在」,先剥掉省略号和结尾的「中」。
    static func stripEllipsis(_ text: String) -> String {
        var t = text
        while t.hasSuffix("…") { t.removeLast() }
        if t.hasSuffix("中") { t.removeLast() }
        return t
    }

    /// 投影到会话区那一步上:状态、标题、行尾一句,以及行下最近两步。
    func apply(to step: inout AgentStep) {
        var link = step.subagent ?? SubagentLink()
        link.threadID = id
        if link.prompt == nil { link.prompt = prompt }
        if link.model == nil { link.model = model }
        if link.effort == nil { link.effort = effort }
        link.stepCount = steps.count
        link.waiting = state == .waiting
        link.startedAt = startedAt
        link.endedAt = endedAt
        link.recent = state.isActive ? Array(steps.suffix(2)) : []
        step.subagent = link
        if let task = prompt ?? link.prompt, !task.isEmpty {
            step.title = Self.title(forPrompt: task)
        } else if let kernelTitle, !kernelTitle.isEmpty {
            step.title = "子智能体：" + kernelTitle
        }
        switch state {
        case .running, .waiting:
            step.state = .running
            step.detail = state == .waiting ? "等你确认" : "第 \(max(steps.count, 1)) 步"
            step.failureNote = nil
        case .done:
            step.state = .done
            step.detail = "\(steps.count) 步，" + (result.map(Self.firstLine) ?? "已完成")
            step.failureNote = nil
        case .failed:
            step.state = .failed
            step.detail = nil
            step.failureNote = failure.map(Self.firstLine) ?? "运行失败"
        case .stopped:
            step.state = .failed
            step.detail = nil
            step.failureNote = failure ?? "已停止"
        }
        step.output = result
        // 派出那一步的耗时 = 子智能体从开始跑到结束(被叫醒重跑时按这一次算)
        if !state.isActive, let endedAt {
            step.duration = max(0, endedAt.timeIntervalSince(startedAt))
        } else if state.isActive {
            step.duration = nil
        }
    }
}
