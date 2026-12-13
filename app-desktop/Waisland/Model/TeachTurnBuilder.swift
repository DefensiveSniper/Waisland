import Foundation

/// 把 `teach.py prompt` 输出的**结构化 segments**（文字步骤 + 关键帧图交错）组装成发给多模态模型的
/// agent 输入（L2 · 「教我做」蒸馏）。
///
/// 只做协议机械活：JSON → `[AgentInputItem]`，把 image 的**相对路径**（相对录制目录）解析成绝对
/// `localImage`，缺图跳过。「说什么 / 怎么交错 / 择优指令」等语义全在 Python（`teach.py`）里，Swift 不碰。
///
/// 契约（teach.py `prompt` stdout）：
/// ```json
/// {"segments": [
///   {"text": "<导语 + 择优指令>"},
///   {"text": "步骤 1：..."}, {"image": "frames/step-001.png"},
///   {"text": "步骤 2：..."}, ...
/// ]}
/// ```
enum TeachTurnBuilder {

    /// 解析 teach.py 的 JSON 输出为结构化输入。任何结构异常都**容错退回**「整串当一条 text」——
    /// 绝不让蒸馏因段结构问题发不出去（best-effort，与全链路一致）。
    static func build(fromJSON json: String, recordingDir: URL) -> [AgentInputItem] {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segs = obj["segments"] as? [[String: Any]], !segs.isEmpty else {
            return [.text(json)]   // 非结构化（旧格式/出错）→ 整串当文本，向后兼容
        }
        var items: [AgentInputItem] = []
        for seg in segs {
            if let t = seg["text"] as? String, !t.isEmpty {
                items.append(.text(t))
            } else if let rel = seg["image"] as? String {
                // 相对录制目录解析成绝对路径；缺图（渲染失败/被删）跳过，不发死路径给内核。
                let abs = recordingDir.appendingPathComponent(rel).path
                if FileManager.default.fileExists(atPath: abs) {
                    items.append(.localImage(path: abs))
                }
            }
        }
        return items.isEmpty ? [.text(json)] : items
    }
}
