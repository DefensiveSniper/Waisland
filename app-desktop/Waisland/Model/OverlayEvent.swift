import Foundation

enum OverlayEvent: Equatable {
    case cell(String, String, String?, String)
    case nested(String, String)
    case cellEnd(String, Bool, String?)
    case progress(String)
    case step(ComputerStep)

    struct ComputerStep: Equatable {
        let ownerID: String?
        let stepID: String
        let completedAt: Date
        let action: String
        let ok: Bool
        let app: String?
        let label: String?
        let cell: String?
        let duration: TimeInterval
        let input: String
        let output: String
        let imagePath: String?
        let inlineImage: Bool
    }

    init?(_ obj: [String: Any]) {
        func field(_ key: String) -> String? {
            (obj[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        guard field("thread") != nil else { return nil }
        switch field("kind") {
        case "step":
            guard let id = field("stepId"), let end = obj["completedAtMs"] as? Double,
                  let action = field("action"), let ok = obj["ok"] as? Bool,
                  let ms = obj["durationMs"] as? Double, ms >= 0,
                  let input = field("input"), let output = obj["output"] as? String else { return nil }
            self = .step(ComputerStep(ownerID: field("ownerId"), stepID: id,
                                      completedAt: Date(timeIntervalSince1970: end / 1000),
                                      action: action, ok: ok, app: field("app"), label: field("label"),
                                      cell: field("cell"), duration: ms / 1000, input: input,
                                      output: output, imagePath: field("imagePath"),
                                      inlineImage: obj["inlineImage"] as? Bool == true))
        case "cell":
            guard let cell = field("cell"), let call = field("callId") else { return nil }
            self = .cell(cell, call, field("description"), field("source") ?? "")
        case "nested":
            // 电脑动作直接携带父级，避免留下没有对应 item 的索引。
            guard field("tool") != "computer", let cell = field("cell"), let call = field("callId") else { return nil }
            self = .nested(cell, call)
        case "cellEnd":
            guard let cell = field("cell"), let ok = obj["ok"] as? Bool else { return nil }
            self = .cellEnd(cell, ok, obj["output"] as? String)
        case "progress", "status":
            guard field("kind") == "status" || field("cell") != nil, let text = field("text") else { return nil }
            self = .progress(text)
        default: return nil
        }
    }

    @MainActor
    func deliver(to bridge: AppServerBridge?) {
        switch self {
        case let .cell(cell, call, description, source):
            bridge?.registerCodeModeCell(cellID: cell, callID: call, description: description, source: source)
        case let .nested(cell, call):
            bridge?.registerCodeModeNested(callID: call, cellID: cell)
        case let .cellEnd(cell, ok, output):
            bridge?.finishCodeModeCell(cellID: cell, ok: ok, output: output)
        case let .progress(text):
            bridge?.injectCodeModeProgress(text: text)
        case let .step(step):
            bridge?.injectComputerStep(step)
        }
    }
}
