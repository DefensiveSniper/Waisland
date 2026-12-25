import Foundation

extension AppServerBridge {
    /// computer-use 的活动状态文案。岛端 CU 互斥闸按该值识别「这个会话正在操作屏幕」，
    /// 与 `statusText(forItem:)` 的 dynamicToolCall 分支共用同一常量，避免字符串漂移。
    static let computerStatusLabel = "操作屏幕…"

    /// 带上被操控 app 的活动文案（上游 `codex/toolSurface` 同义：执行侧声明「本次动作作用于
    /// 哪个 surface」，UI 据此渲染归属）。拿不到 app 名时退回通用文案。
    static func computerStatusLabel(app: String?) -> String {
        guard let app, !app.isEmpty else { return computerStatusLabel }
        return "操作 \(app)…"
    }

    /// 是否为 CU 活动文案 —— 互斥闸的判定入口。带 app 名后不能再用等值比较，
    /// 但两种形态都只由上面那个工厂产生，前后缀足以判定。
    static func isComputerStatus(_ s: String) -> Bool {
        s == computerStatusLabel || (s.hasPrefix("操作 ") && s.hasSuffix("…"))
    }

    /// 更新「正在操作 <app>」的活动文案。
    func injectComputerActivity(app: String?) {
        withLock { activeTurn }?.yield(.status(Self.computerStatusLabel(app: app)))
    }

    /// 一个 code mode cell 的归属。exec 步骤行的 id 就是发起它的 call_id,父子树按 `callID` 挂。
    struct CodeModeCell {
        let callID: String
        let description: String?
        /// JS 原文。实时链没有别处能拿到(exec 不产出 thread item),父行的详情窗靠它。
        let source: String
    }

    // 与当前线程共用桥接锁。终态只留尚待 JSON-RPC 消费的父子 ID。
    struct CodeModeIndex {
        private(set) var cells: [String: CodeModeCell] = [:]
        private(set) var nested: [String: (cell: String, parent: String)] = [:]

        // 两路事件可交错。只为先完成的嵌套调用记录 ID，到本轮结束为止。
        private var earlyCompletions = Set<String>()
        private var pendingBindings: [String: Set<String>] = [:]

        @discardableResult
        mutating func start(_ id: String, cell: CodeModeCell) -> [String] {
            cells[id] = cell
            guard let waiting = pendingBindings.removeValue(forKey: id) else { return [] }
            return waiting.compactMap { bind($0, to: id) == nil ? nil : $0 }
        }

        mutating func bind(_ callID: String, to id: String) -> String? {
            guard let cell = cells[id] else {
                pendingBindings[id, default: []].insert(callID)
                return nil
            }
            if earlyCompletions.remove(callID) != nil { return cell.callID }
            nested[callID] = (id, cell.callID)
            return nil
        }

        mutating func parent(of callID: String, completed: Bool) -> String? {
            if completed { return nested.removeValue(forKey: callID)?.parent }
            return nested[callID]?.parent
        }

        // 终态已发入回复流，再检查交错到达的归属，保证修正事件排在步骤之后。
        mutating func reconcile(_ callID: String) -> String? {
            if let parent = nested.removeValue(forKey: callID)?.parent { return parent }
            earlyCompletions.insert(callID)
            return nil
        }

        mutating func finish(_ id: String, streaming: Bool) -> CodeModeCell? {
            guard let cell = cells.removeValue(forKey: id) else { return nil }
            if !streaming { nested = nested.filter { $0.value.cell != id } }
            return cell
        }

        // yield 后的 Cell 仍可跨轮调用工具，保留它的关联。
        mutating func endTurn() {
            earlyCompletions.removeAll()
            pendingBindings.removeAll()
            nested = nested.filter { cells[$0.value.cell] != nil }
        }
    }

    /// exec 起跑:建索引,并合成一条父行 —— 实时链没有别的来源(内核不发 EventMsg)。
    func registerCodeModeCell(cellID: String, callID: String, description: String?,
                              source: String) {
        let cell = CodeModeCell(callID: callID, description: description, source: source)
        let (turn, completed) = withLock { (activeTurn, codeMode.start(cellID, cell: cell)) }
        turn?.yield(.step(Self.execParentStep(callID: callID, source: source,
                                              description: description, state: .running)))
        for child in completed { turn?.yield(.stepParent(child: child, parent: callID)) }
    }

    /// cell 内一次嵌套调用:记下归属,后续该 call_id 的 thread item 即挂为子行。
    func registerCodeModeNested(callID: String, cellID: String) {
        let (turn, parent) = withLock { (activeTurn, codeMode.bind(callID, to: cellID)) }
        if let parent { turn?.yield(.stepParent(child: callID, parent: parent)) }
    }

    /// cell 终态:父行落定(实时链唯一的终态信号,输出也只能从这里带 —— exec 不产出
    /// thread item,不接住详情窗就永远空着)。
    func finishCodeModeCell(cellID: String, ok: Bool, output: String? = nil) {
        let (turn, cell) = withLock { () -> (AsyncStream<AgentEvent>.Continuation?, CodeModeCell?) in
            (activeTurn, codeMode.finish(cellID, streaming: activeTurn != nil))
        }
        guard let cell else { return }
        turn?.yield(.step(Self.execParentStep(callID: cell.callID, source: cell.source,
                                              description: cell.description,
                                              state: ok ? .done : .failed, output: output)))
    }

    /// exec 父行。id 取 exec 自身的 call_id —— 与 resume 链(rollout 的 custom_tool_call)
    /// 同值,两条链的父行 id 一致。
    static func execParentStep(callID: String, source: String, description: String? = nil,
                               state: AgentStep.State, output: String? = nil) -> AgentStep {
        let (detail, full) = commandDetail(source)
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedDesc.flatMap { $0.isEmpty ? nil : $0 } ?? commandTitle(source)
        var step = AgentStep(id: callID, title: title, detail: detail,
                             state: state, failureNote: state == .failed ? "脚本失败" : nil,
                             full: full, raw: source,
                             output: output.map { String($0.prefix(20000)) })
        step.kind = .code
        return step
    }

    func parentCallID(forNested callID: String, completed: Bool = false) -> String? {
        withLock { codeMode.parent(of: callID, completed: completed) }
    }

    func publishCompletedStep(_ snapshot: AgentStep, to turn: AsyncStream<AgentEvent>.Continuation) {
        var step = snapshot
        step.parentID = parentCallID(forNested: step.id, completed: true)
        turn.yield(.step(step))
        guard step.parentID == nil, step.id.hasPrefix("exec-") else { return }
        if let parent = withLock({ codeMode.reconcile(step.id) }) {
            turn.yield(.stepParent(child: step.id, parent: parent))
        }
    }

    /// exec 程序 progress() 的叙事行,写给用户看,驱动实时状态行。
    func injectCodeModeProgress(text: String) {
        withLock { activeTurn }?.yield(.status(text))
    }

    /// 跨轮电脑动作沿用发起脚本的调用 ID。
    func injectComputerStep(_ event: OverlayEvent.ComputerStep) {
        let (turn, parent) = withLock {
            (activeTurn, event.cell.flatMap { event.ownerID ?? codeMode.cells[$0]?.callID })
        }
        turn?.yield(.step(Self.computerStep(event, parent: parent)))
    }

    static func computerStep(_ event: OverlayEvent.ComputerStep, parent: String?) -> AgentStep {
        let verb = computerActionLabel(event.action)
        // 电脑动作仅上报终态，按内核耗时还原车道时间区间。
        return AgentStep(
            id: event.stepID,
            title: event.app.map { "\(verb) \($0)" } ?? verb,
            detail: event.label,
            state: event.ok ? .done : .failed,
            failureNote: event.ok ? nil : "动作未生效",
            raw: event.input, output: event.output, imagePath: event.imagePath,
            inlineComputerImage: event.inlineImage,
            parentID: parent, startedAt: event.completedAt.addingTimeInterval(-event.duration),
            duration: event.duration, kind: .computer)
    }

    /// CU 动作 → 中文动词。未收录的动作直接回原名，不猜。
    static func computerActionLabel(_ action: String) -> String {
        switch action {
        case "get_app_state":            return "读取状态"
        case "click":                    return "点击"
        case "type_text":                return "输入"
        case "press_key":                return "按键"
        case "scroll":                   return "滚动"
        case "drag":                     return "拖拽"
        case "set_value":                return "填值"
        case "select_text":              return "选择文本"
        case "perform_secondary_action": return "执行 AX 动作"
        case "find_elements":            return "查找元素"
        case "inspect_element":          return "查看元素"
        case "zoom":                     return "放大查看"
        case "batch":                    return "批量操作"
        case "list_apps":                return "列出应用"
        default:                         return action
        }
    }
}
