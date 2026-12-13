import Foundation

/// 向量索引中两个画像事实之间的只读语义相似关系。
struct MemoryGraphSemanticLink: Identifiable, Equatable, Decodable {
    let sourceFactID: String
    let targetFactID: String
    let score: Double

    var id: String { "\(sourceFactID)<->\(targetFactID)" }

    private enum CodingKeys: String, CodingKey {
        case sourceFactID = "source_id"
        case targetFactID = "target_id"
        case score
    }
}

/// 只读运行图谱投影脚本；不会启动 embedding，也不会写入画像或向量库。
enum MemoryGraphDataSource {
    /// 从现有向量索引读取稀疏语义关系，并过滤掉当前画像中不存在的旧向量。
    static func loadSemanticLinks(validFactIDs: Set<String>) -> [MemoryGraphSemanticLink] {
        guard !validFactIDs.isEmpty,
              let script = AppPaths.toolScript("evolve/profile_graph.py")
        else { return [] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script, "--min-score", "0.64",
                             "--max-degree", "2", "--max-edges", "24"]
        process.environment = AppPaths.toolEnvironment()
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let links = try? JSONDecoder().decode([MemoryGraphSemanticLink].self, from: data)
        else { return [] }

        return links.filter {
            $0.sourceFactID != $0.targetFactID
                && validFactIDs.contains($0.sourceFactID)
                && validFactIDs.contains($0.targetFactID)
        }
    }
}
