import Foundation

/// 一条要装的 hook:事件、matcher(nil 即全部)、超时秒数。
struct HookSpec: Equatable {
    let event: String
    let matcher: String?
    let timeout: Int

    init(_ event: String, matcher: String? = nil, timeout: Int = 5) {
        self.event = event
        self.matcher = matcher
        self.timeout = timeout
    }

    func group(command: String) -> HookJSON {
        var members: [HookJSON.Member] = []
        if let matcher { members.append(.init(key: "matcher", value: .string(matcher))) }
        members.append(.init(key: "hooks", value: .array([.object([
            .init(key: "type", value: .string("command")),
            .init(key: "command", value: .string(command)),
            .init(key: "timeout", value: .number(String(timeout))),
        ])])))
        return .object(members)
    }
}

/// Claude Code 格式的 `hooks` 对象(Codex、dsh 桥接同格式)上的增删:只动命令指向 wai-hook 的条目。
enum HookConfigMerge {
    struct Located: Equatable {
        let event: String
        let groupIndex: Int
        let handlerIndex: Int
        let group: HookJSON
        let handler: HookJSON
    }

    /// 根对象里 `hooks` 不是对象时拒绝改写。
    static func hooksObject(of root: HookJSON, path: String) throws -> HookJSON {
        guard case .object = root else {
            throw HookInstallError.unsupportedLayout(path: path, reason: "顶层不是 JSON 对象")
        }
        guard let hooks = root["hooks"] else { return .object([]) }
        guard case .object = hooks else {
            throw HookInstallError.unsupportedLayout(path: path, reason: "hooks 不是对象")
        }
        return hooks
    }

    static func waiHandlers(in hooks: HookJSON) -> [Located] {
        var found: [Located] = []
        for member in hooks.members ?? [] {
            for (gi, group) in (member.value.arrayValue ?? []).enumerated() {
                for (hi, handler) in (group["hooks"]?.arrayValue ?? []).enumerated()
                where isWai(handler) {
                    found.append(Located(event: member.key, groupIndex: gi, handlerIndex: hi,
                                         group: group, handler: handler))
                }
            }
        }
        return found
    }

    static func isWai(_ handler: HookJSON) -> Bool {
        handler["command"]?.stringValue.map(HookHelper.isWaiHookCommand) ?? false
    }

    /// 把 WAI 的条目调整为恰好 `specs`(传空即卸载);已有的纯 WAI 分组原位更新,没有才追加到末尾。
    /// `preserveIndices`:清空的分组后面还有别家分组时留空占位,别家下标不变(Codex 信任记录按下标记)。
    static func reconcile(_ hooks: HookJSON, specs: [HookSpec], command: String,
                          preserveIndices: Bool) -> HookJSON {
        var result = hooks
        var pending = specs
        for member in hooks.members ?? [] {
            guard let groups = member.value.arrayValue else { continue }
            let specIndex = pending.firstIndex { $0.event == member.key }
            let desired = specIndex.map { pending[$0].group(command: command) }
            if let specIndex { pending.remove(at: specIndex) }
            if let updated = place(desired, in: groups, preserveIndices: preserveIndices) {
                result.set(member.key, updated.isEmpty ? nil : .array(updated))
            }
        }
        for spec in pending {
            result.set(spec.event, .array([spec.group(command: command)]))
        }
        return result
    }

    /// 返回 nil 表示该事件无需改动。
    private static func place(_ desired: HookJSON?, in groups: [HookJSON],
                              preserveIndices: Bool) -> [HookJSON]? {
        var out = groups
        var placed = false
        var emptied: Set<Int> = []
        var changed = false
        for (gi, group) in groups.enumerated() {
            guard let handlers = group["hooks"]?.arrayValue else { continue }
            let mine = handlers.filter(isWai)
            guard !mine.isEmpty else { continue }
            if mine.count == handlers.count, !placed, let desired {
                placed = true
                if group != desired { out[gi] = desired; changed = true }
                continue
            }
            var trimmed = group
            trimmed.set("hooks", .array(handlers.filter { !isWai($0) }))
            out[gi] = trimmed
            changed = true
            if mine.count == handlers.count { emptied.insert(gi) }
        }
        if !placed, let desired {
            out.append(desired)
            changed = true
        }
        guard changed else { return nil }
        // 只删排在末尾的空分组,删了不会挪动任何别家分组的下标
        var keep = [Bool](repeating: true, count: out.count)
        if preserveIndices {
            var gi = out.count - 1
            while gi >= 0, emptied.contains(gi) { keep[gi] = false; gi -= 1 }
        } else {
            for gi in emptied { keep[gi] = false }
        }
        return out.enumerated().filter { keep[$0.offset] }.map(\.element)
    }

    /// 有 WAI 条目但与 specs 不一致时为 outdated;根据计划结果判定,不重复实现比较规则。
    static func status(current: HookJSON, specs: [HookSpec], command: String,
                       preserveIndices: Bool) -> HookInstallStatus {
        if waiHandlers(in: current).isEmpty { return .notInstalled }
        let planned = reconcile(current, specs: specs, command: command, preserveIndices: preserveIndices)
        return planned == current ? .installed : .outdated
    }
}

/// 读写 Claude Code 格式 hook 配置文件的公共部分。
struct HookJSONFile {
    let url: URL
    let before: Data?
    let root: HookJSON
    let style: HookJSON.Style

    init(url: URL) throws {
        self.url = url
        before = HookFileIO.read(url)
        guard let data = before, !data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) else {
            root = .object([])
            style = HookJSON.Style()
            return
        }
        do {
            root = try HookJSON.parse(data)
        } catch {
            throw HookInstallError.unreadable(path: url.path, reason: "\(error)")
        }
        style = HookJSON.Style.detect(String(decoding: data, as: UTF8.self))
    }

    func hooks() throws -> HookJSON { try HookConfigMerge.hooksObject(of: root, path: url.path) }

    /// 写回整份文件:hooks 被清空时去掉该键;`deleteWhenEmpty` 时整份只剩空对象就删文件。
    func change(hooks newHooks: HookJSON, deleteWhenEmpty: Bool) -> HookInstallPlan.FileChange {
        guard newHooks != (root["hooks"] ?? .object([])) else {
            return .init(url: url, before: before, after: before)
        }
        var updated = root
        updated.set("hooks", (newHooks.members ?? []).isEmpty ? nil : newHooks)
        if deleteWhenEmpty, (updated.members ?? []).isEmpty {
            return .init(url: url, before: before, after: nil)
        }
        return .init(url: url, before: before, after: Data(updated.pretty(style).utf8))
    }
}
