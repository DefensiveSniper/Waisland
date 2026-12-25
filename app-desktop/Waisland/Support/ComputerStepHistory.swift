import Foundation

/// 会话记录与附件目录共用文件名，按轮读取动作。
enum ComputerStepHistory {
    static func directory(for rollout: URL) -> URL {
        rollout.deletingPathExtension().appendingPathExtension("computer")
    }

    static func remove(for rollout: URL) throws {
        let dir = directory(for: rollout)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func read(thread: String?, turn: String?, rollout: URL) -> [String: [AgentStep]] {
        guard let thread, let turn, !turn.isEmpty,
              turn.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return [:] }
        let dir = directory(for: rollout)
        let file = dir.appendingPathComponent(turn + ".steps")
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return [:] }
        var groups: [String: [AgentStep]] = [:]
        for line in data.split(separator: 10) {
            guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  row["thread"] as? String == thread, case .step(let event) = OverlayEvent(row),
                  let owner = event.ownerID else { continue }
            var step = AppServerBridge.computerStep(event, parent: event.cell == nil ? nil : owner)
            step.imagePath = event.imagePath.flatMap { screenshot($0, in: dir) }
            groups[owner, default: []].append(step)
        }
        return groups
    }

    // 只接受当前会话目录内的截图文件名。
    private static func screenshot(_ name: String, in dir: URL) -> String? {
        let image = dir.appendingPathComponent(name)
        guard image.lastPathComponent == name, ["jpg", "png"].contains(image.pathExtension),
              image.resolvingSymlinksInPath().deletingLastPathComponent().path == dir.resolvingSymlinksInPath().path,
              FileManager.default.fileExists(atPath: image.path) else { return nil }
        return image.path
    }

    /// 窗口可跨线程保留消息，连续分叉时按图片当前所属目录判断来源。
    @MainActor
    static func rebind(_ messages: [ChatMessage], from sourceID: String, to rollout: URL) {
        let dir = directory(for: rollout)
        for message in messages {
            var paths: [String: String] = [:]
            for index in message.steps.indices where message.steps[index].kind == .computer {
                guard let old = message.steps[index].imagePath else { continue }
                let image = URL(fileURLWithPath: old)
                guard image.deletingLastPathComponent().lastPathComponent.hasSuffix("-\(sourceID).computer"),
                      let path = screenshot(image.lastPathComponent, in: dir) else { continue }
                paths[old] = path
                message.steps[index].imagePath = path
            }
            if !paths.isEmpty { message.imagePaths = message.imagePaths.map { paths[$0] ?? $0 } }
        }
    }
}
