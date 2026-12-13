import Foundation

/// One distilled "about you" fact (`profile.jsonl`), the evolve brain's truth source
/// for 「学到的关于我」. Editable/deletable in the panel; delete 删行 + 抽向量,
/// 由 profile.py(固结)、recall.py(检索)与向量库 prune 三处同步。
struct EvolveProfileFact: Identifiable, Equatable {
    let factId: String
    let category: String       // identity | preference | communication | context | tool
    let key: String
    let value: String
    let confidence: Double
    let source: String         // distill | remember | user_edit
    let firstSeen: String
    let lastConfirmed: String
    let confirmations: Int
    let provenance: [String]
    var id: String { factId }

    /// 构造一条画像事实；新增观测字段提供默认值，便于测试与离屏样例只填必要信息。
    init(factId: String, category: String, key: String, value: String,
         confidence: Double, source: String, firstSeen: String = "",
         lastConfirmed: String = "", confirmations: Int = 0,
         provenance: [String] = []) {
        self.factId = factId
        self.category = category
        self.key = key
        self.value = value
        self.confidence = confidence
        self.source = source
        self.firstSeen = firstSeen
        self.lastConfirmed = lastConfirmed
        self.confirmations = confirmations
        self.provenance = provenance
    }
}

/// `status.json` 快照(每轮**完整** pipeline 结束时写一次)。
///
/// 这里只保留没有实时来源的字段:episodes/struggles 统计的 episodes.jsonl 由 pipeline 独占
/// append(挣扎判定 `sg.is_struggle_success` 也只在 Python 侧),快照与文件天然同步;lastRun
/// 本身描述的就是那一轮。画像数**不进快照**——面板改为实时读盘(见
/// LearnedSettingsTab 概览区):`remember` 工具直接写 profile.jsonl、面板删除只触发
/// `--render-only`(pipeline.py 那条分支渲染完 COOKBOOK 就 return,根本走不到 write_status),
/// 快照里的同名字段会一直停在上次完整 pipeline 的数字上,留着必然与列表对不上。
struct EvolveStatus {
    var episodes = 0
    var struggles = 0
    var lastRun = ""
}

/// 读写自进化管线在 `~/.wai/evolve` 下长出来的数据——画像事实、连招、实体、状态——
/// 供设置 ▸ 学到的关于我 面板使用;另把用户的审批决定记进 approvals.jsonl(任务层读它)。
enum EvolveStore {
    /// 与 Python 侧同名环境变量对齐(tools/evolve 全线已认它):离屏出图/自检可指到
    /// 临时目录,不必拿用户真实的注入面当夹具。
    static var root: URL {
        if let override = ProcessInfo.processInfo.environment["WAI_EVOLVE_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wai/evolve", isDirectory: true)
    }
    // MARK: - Reads

    /// 「关于你」事实(profile.jsonl):evolve 大脑跨会话固结的用户画像。按置信降序——
    /// 面板与注入同源(render.py 也读它),用户在此删除即从注入消失。
    static func loadProfile() -> [EvolveProfileFact] {
        return jsonl("profile.jsonl").compactMap { o -> EvolveProfileFact? in
            guard let fid = o["id"] as? String, let cat = o["category"] as? String,
                  let key = o["key"] as? String, let value = o["value"] as? String
            else { return nil }
            let conf = (o["confidence"] as? NSNumber)?.doubleValue ?? (o["confidence"] as? Double) ?? 0
            let confirmations = (o["confirmations"] as? NSNumber)?.intValue
                ?? (o["confirmations"] as? Int) ?? 0
            let provenance = o["provenance"] as? [String] ?? []
            return EvolveProfileFact(factId: fid, category: cat, key: key, value: value,
                                     confidence: conf, source: (o["source"] as? String) ?? "",
                                     firstSeen: (o["first_seen"] as? String) ?? "",
                                     lastConfirmed: (o["last_confirmed"] as? String) ?? "",
                                     confirmations: confirmations, provenance: provenance)
        }.sorted { $0.confidence > $1.confidence }
    }

    static func loadStatus() -> EvolveStatus {
        var s = EvolveStatus()
        let url = root.appendingPathComponent("status.json")
        guard let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return s }
        s.episodes = (o["episodes"] as? Int) ?? 0
        s.struggles = (o["struggle_success"] as? Int) ?? 0
        s.lastRun = (o["last_run"] as? String) ?? ""
        return s
    }

    // MARK: - Mutations (user edits = training labels)

    /// 删一条「关于你」事实:走 `profile.py --forget <id> --source panel`(画像唯一写入口:
    /// 删行、记一条来源为 panel 的 delete 事件、抽向量)。后台跑,完成后回主线程刷新并重渲 COOKBOOK。
    /// 删除事件经增量同步告诉各会话「用户在设置里删除」;不留墓碑。
    static func deleteFact(_ f: EvolveProfileFact, completion: @escaping @MainActor () -> Void) {
        guard let script = AppPaths.toolScript("evolve/profile.py") else { return }
        let env = AppPaths.toolEnvironment()
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", script, "--forget", f.factId, "--source", "panel"]
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil { p.waitUntilExit() }
            await MainActor.run {
                runPipelineSoon()
                completion()
            }
        }
    }

    /// evolve 文件写入串行队列:logApproval 从 app-server 回调线程、removeLine 从 UI
    /// 线程,需串行化避免交错写坏行(Python pipeline 也读这些文件)。
    private static let ioQueue = DispatchQueue(label: "wai.evolve.io")

    /// 串行 + throwing 追加一行(不抛 NSException;无现存文件时回退原子写)。
    private static func appendData(_ data: Data, to url: URL) {
        ioQueue.sync {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd(); _ = try? handle.write(contentsOf: data); _ = try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// 用户对命令审批的决定(accept / cancel)是学习信号:任务层(tasks.py)据此判断
    /// 一轮任务里用户放行了什么、拒绝了什么。
    static func logApproval(command: String, decision: String, params: [String: Any] = [:]) {
        var obj: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "command": String(command.prefix(300)),
            "decision": decision,
        ]
        // 审批请求自带线程/轮次/调用 ID:离线侧据此精确归属,不再靠命令模板猜
        for (key, field) in [("threadId", "thread_id"), ("turnId", "turn_id"), ("itemId", "item_id")] {
            if let value = params[key] as? String, !value.isEmpty { obj[field] = value }
        }
        guard let line = try? JSONSerialization.data(withJSONObject: obj) else { return }
        var data = line
        data.append(Data("\n".utf8))
        appendData(data, to: root.appendingPathComponent("approvals.jsonl"))
    }

    struct EvolveRoutine: Identifiable, Equatable {
        let a: String
        let b: String
        let n: Int
        var id: String { "\(a)→\(b)" }
    }

    struct EvolveEntity: Identifiable, Equatable {
        let name: String
        let type: String
        let n: Int
        var id: String { name }
    }

    static func loadRoutines() -> [EvolveRoutine] {
        jsonl("routines.jsonl").compactMap { o in
            guard let a = o["a"] as? String, let b = o["b"] as? String else { return nil }
            return EvolveRoutine(a: a, b: b, n: (o["n"] as? Int) ?? 0)
        }
    }

    static func loadEntities() -> [EvolveEntity] {
        jsonl("entities.jsonl").compactMap { o in
            guard let name = o["name"] as? String else { return nil }
            return EvolveEntity(name: name, type: (o["type"] as? String) ?? "", n: (o["n"] as? Int) ?? 0)
        }
    }

    static func deleteRoutine(_ r: EvolveRoutine) {
        removeLine(file: "routines.jsonl") { $0.contains("\"a\": \"\(r.a)\"") && $0.contains("\"b\": \"\(r.b)\"") }
        runPipelineSoon()
    }

    static func deleteEntity(_ e: EvolveEntity) {
        removeLine(file: "entities.jsonl") { $0.contains("\"name\": \"\(e.name)\"") }
        runPipelineSoon()
    }

    private static func jsonl(_ file: String) -> [[String: Any]] {
        let url = root.appendingPathComponent(file)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    private static func removeLine(file: String, where match: (String) -> Bool) {
        ioQueue.sync {
            let url = root.appendingPathComponent(file)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            let kept = text.split(separator: "\n").map(String.init).filter { !match($0) }
            try? (kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n"))
                .write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Fire one background consolidation round so edits reflect into COOKBOOK.md
    /// (flock-guarded + idempotent on the Python side, safe to spam).
    static func runPipelineSoon() {
        EvolvePipelineRunner.shared.runRenderOnly()
    }
}
