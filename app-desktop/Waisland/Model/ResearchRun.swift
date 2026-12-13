import Foundation
import Combine

enum ResearchStageID: String, Codable, CaseIterable, Hashable, Sendable {
    case stage0 = "stage_0"
    case stage1 = "stage_1"
    case stage2 = "stage_2"

    var indexBadge: String {
        switch self {
        case .stage0: return "01"
        case .stage1: return "02"
        case .stage2: return "03"
        }
    }

    var shortTag: String {
        switch self {
        case .stage0: return "S0"
        case .stage1: return "S1"
        case .stage2: return "S2"
        }
    }

    var title: String {
        switch self {
        case .stage0: return "文献获取与精读"
        case .stage1: return "局限深挖与创新提案"
        case .stage2: return "子集小验证"
        }
    }

    var canvasGroupTitle: String {
        switch self {
        case .stage0: return "并发子智能体（Map）"
        case .stage1: return "局限审核 & 联网查新"
        case .stage2: return "子集小验证与规范审计"
        }
    }
}

enum ResearchStageState: String, Codable, Hashable, Sendable {
    case pending
    case running
    case done
    case failed

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.lowercased() ?? "pending"
        self = ResearchStageState(rawValue: raw) ?? .pending
    }
}

enum ResearchWorkerState: String, Codable, Hashable, Sendable {
    case working
    case waiting
    case background
    case done
    case failed

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.lowercased() ?? "waiting"
        switch raw {
        case "working", "running": self = .working
        case "waiting": self = .waiting
        case "background", "bg": self = .background
        case "done", "completed": self = .done
        case "failed", "error": self = .failed
        default: self = .waiting
        }
    }

    var isActive: Bool {
        self == .working || self == .background
    }
}

enum ResearchRunStatus: String, Codable, Hashable, Sendable {
    case running
    case completed
    case failed
    case paused

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.lowercased() ?? "running"
        self = ResearchRunStatus(rawValue: raw) ?? .running
    }
}

enum ResearchCurrentStage: String, Codable, Hashable, Sendable {
    case stage0Literature = "stage_0_literature"
    case stage1Ideation = "stage_1_ideation"
    case stage2Validation = "stage_2_validation"
    case completed = "completed"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.lowercased() ?? "stage_0_literature"
        switch raw {
        case "stage_0_literature", "stage_0": self = .stage0Literature
        case "stage_1_ideation", "stage_1": self = .stage1Ideation
        case "stage_2_validation", "stage_2": self = .stage2Validation
        case "completed", "done": self = .completed
        default: self = .stage0Literature
        }
    }

    var activeStageID: ResearchStageID? {
        switch self {
        case .stage0Literature: return .stage0
        case .stage1Ideation: return .stage1
        case .stage2Validation: return .stage2
        case .completed: return nil
        }
    }

    var shortTag: String {
        switch self {
        case .stage0Literature: return "S0"
        case .stage1Ideation: return "S1"
        case .stage2Validation: return "S2"
        case .completed: return "GO"
        }
    }
}

enum ResearchLiteratureChannel: String, Codable, Hashable, Sendable {
    case l0 = "L0"
    case l1 = "L1"
    case l2 = "L2"
    case l3 = "L3"

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self))?.uppercased() ?? "L1"
        self = ResearchLiteratureChannel(rawValue: raw) ?? .l1
    }

    var label: String {
        switch self {
        case .l0: return "L0 Wiki 复用"
        case .l1: return "L1 开放直下"
        case .l2: return "L2 科研通"
        case .l3: return "L3 本机自传"
        }
    }
}

/// 单个科研运行的目录与标准产物路径集合。
struct ResearchRunPaths: Equatable, Sendable {
    let runID: String
    let root: URL

    static var defaultRoot: URL { AppPaths.researchRoot }

    init(runID: String, root: URL? = nil) {
        self.runID = runID
        self.root = (root ?? Self.defaultRoot).standardizedFileURL
    }

    var runDirectory: URL { root.appendingPathComponent(runID, isDirectory: true) }
    var boardFile: URL { runDirectory.appendingPathComponent("board.json") }
    var eventsFile: URL { runDirectory.appendingPathComponent("events.jsonl") }
    var sessionMetaFile: URL { runDirectory.appendingPathComponent("session.json") }
    var lockFile: URL { runDirectory.appendingPathComponent(".board.lock") }
    var inboxDirectory: URL { runDirectory.appendingPathComponent("inbox", isDirectory: true) }

    var literatureDirectory: URL { runDirectory.appendingPathComponent("00_literature", isDirectory: true) }
    var candidatesFile: URL { literatureDirectory.appendingPathComponent("candidates.json") }
    var ablesciPendingFile: URL { literatureDirectory.appendingPathComponent("ablesci_pending.json") }
    var rawLiteratureDirectory: URL { literatureDirectory.appendingPathComponent("raw", isDirectory: true) }
    var papersMatrixFile: URL { literatureDirectory.appendingPathComponent("papers_matrix.json") }
    var synthesisFile: URL { literatureDirectory.appendingPathComponent("synthesis.md") }

    var ideationDirectory: URL { runDirectory.appendingPathComponent("01_ideation", isDirectory: true) }
    var limitationsFile: URL { ideationDirectory.appendingPathComponent("limitations.json") }
    var ideasDirectory: URL { ideationDirectory.appendingPathComponent("ideas", isDirectory: true) }
    var noveltyRankingFile: URL { ideationDirectory.appendingPathComponent("novelty_ranking.json") }

    var validationDirectory: URL { runDirectory.appendingPathComponent("02_subset_validation", isDirectory: true) }
    var baselineReportFile: URL { validationDirectory.appendingPathComponent("baseline_report.json") }
    var trialsDirectory: URL { validationDirectory.appendingPathComponent("trials", isDirectory: true) }
    var specAuditFile: URL { validationDirectory.appendingPathComponent("spec_audit.json") }
    var goNoGoReportFile: URL { validationDirectory.appendingPathComponent("go_nogo_report.md") }

    /// 解析产物引用为本地 URL，优先命中运行目录与知识库目录，并拒绝越界路径。
    func resolveArtifactURL(_ ref: String, wikiRoot: URL = AppPaths.wikiRoot,
                            fileManager: FileManager = .default) -> URL? {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        let segments = trimmed.split(separator: "/")
        guard !segments.contains("..") else { return nil }

        let runCandidate = runDirectory.appendingPathComponent(trimmed).standardizedFileURL
        if fileManager.fileExists(atPath: runCandidate.path) {
            return runCandidate
        }

        let wikiBase = wikiRoot.standardizedFileURL
        let wikiDirect = wikiBase.appendingPathComponent(trimmed).standardizedFileURL
        if fileManager.fileExists(atPath: wikiDirect.path) {
            return wikiDirect
        }
        if trimmed.hasPrefix("wiki/") {
            let stripped = String(trimmed.dropFirst(5))
            let alt = wikiBase.appendingPathComponent(stripped).standardizedFileURL
            if fileManager.fileExists(atPath: alt.path) { return alt }
            return wikiDirect
        }
        if trimmed.hasPrefix("sources/") || trimmed.hasPrefix("topics/") || trimmed.hasPrefix("projects/") {
            let nested = wikiBase.appendingPathComponent("wiki/" + trimmed).standardizedFileURL
            if fileManager.fileExists(atPath: nested.path) { return nested }
            return wikiDirect
        }
        return runCandidate
    }

    static func makeRunID(direction: String, date: Date = Date(), suffix: String? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        let day = formatter.string(from: date)
        let slug = makeSlug(from: direction)
        let tail = suffix ?? String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(4))
        return "\(day)-\(slug)-\(tail)"
    }

    private static func makeSlug(from text: String) -> String {
        var parts: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        let joined = parts.prefix(4).joined(separator: "-")
        let clipped = String(joined.prefix(24)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return clipped.isEmpty ? "topic" : clipped
    }
}

struct ResearchStageSummary: Codable, Equatable, Sendable {
    var state: ResearchStageState
    var summary: String
    var startedAt: String?
    var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case state, summary
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }

    init(state: ResearchStageState = .pending, summary: String = "",
         startedAt: String? = nil, updatedAt: String? = nil) {
        self.state = state
        self.summary = summary
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(ResearchStageState.self, forKey: .state) ?? .pending
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

struct ResearchWorker: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var role: String
    var stage: String
    var target: String
    var state: ResearchWorkerState
    var detail: String
    var docRef: String?
    var startedAt: String?
    var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, role, stage, target, state, detail
        case docRef = "doc_ref"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }

    init(id: String, role: String, stage: String, target: String, state: ResearchWorkerState,
         detail: String = "", docRef: String? = nil, startedAt: String? = nil, updatedAt: String? = nil) {
        self.id = id
        self.role = role
        self.stage = stage
        self.target = target
        self.state = state
        self.detail = detail
        self.docRef = docRef
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        stage = try c.decodeIfPresent(String.self, forKey: .stage) ?? ResearchStageID.stage0.rawValue
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        state = try c.decodeIfPresent(ResearchWorkerState.self, forKey: .state) ?? .waiting
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        docRef = try c.decodeIfPresent(String.self, forKey: .docRef)
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

struct ResearchLiteratureStats: Codable, Equatable, Sendable {
    var discovered: Int
    var shortlisted: Int
    var wikiHit: Int
    var oaDone: Int
    var ablesciPending: Int
    var userUpload: Int
    var cardsReady: Int

    enum CodingKeys: String, CodingKey {
        case discovered, shortlisted
        case wikiHit = "wiki_hit"
        case oaDone = "oa_done"
        case ablesciPending = "ablesci_pending"
        case userUpload = "user_upload"
        case cardsReady = "cards_ready"
    }

    init(discovered: Int = 0, shortlisted: Int = 0, wikiHit: Int = 0, oaDone: Int = 0,
         ablesciPending: Int = 0, userUpload: Int = 0, cardsReady: Int = 0) {
        self.discovered = discovered
        self.shortlisted = shortlisted
        self.wikiHit = wikiHit
        self.oaDone = oaDone
        self.ablesciPending = ablesciPending
        self.userUpload = userUpload
        self.cardsReady = cardsReady
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        discovered = try c.decodeIfPresent(Int.self, forKey: .discovered) ?? 0
        shortlisted = try c.decodeIfPresent(Int.self, forKey: .shortlisted) ?? 0
        wikiHit = try c.decodeIfPresent(Int.self, forKey: .wikiHit) ?? 0
        oaDone = try c.decodeIfPresent(Int.self, forKey: .oaDone) ?? 0
        ablesciPending = try c.decodeIfPresent(Int.self, forKey: .ablesciPending) ?? 0
        userUpload = try c.decodeIfPresent(Int.self, forKey: .userUpload) ?? 0
        cardsReady = try c.decodeIfPresent(Int.self, forKey: .cardsReady) ?? 0
    }
}

/// 兼容 board 摘要条目与 candidates 清单条目的文献模型。
struct ResearchLiteratureItem: Identifiable, Codable, Equatable, Sendable {
    var id: String { paperID }
    var paperID: String
    var title: String
    var authors: [String]
    var year: Int?
    var venue: String
    var doi: String?
    var arxivID: String?
    var abstract: String?
    var citationCount: Int?
    var oaURL: String?
    var htmlURL: String?
    var channel: ResearchLiteratureChannel
    var state: String
    var core: Bool
    var assistID: String?
    var wikiPath: String?
    var rawPath: String?
    var extractedPath: String?
    var codeURL: String?
    var note: String

    enum CodingKeys: String, CodingKey {
        case paperID = "paper_id"
        case title, authors, year, venue, doi
        case arxivID = "arxiv_id"
        case abstract
        case citationCount = "citation_count"
        case oaURL = "oa_url"
        case htmlURL = "html_url"
        case channel, state, core
        case assistID = "assist_id"
        case wikiPath = "wiki_path"
        case rawPath = "raw_path"
        case extractedPath = "extracted_path"
        case codeURL = "code_url"
        case note
    }

    init(paperID: String, title: String, authors: [String] = [], year: Int? = nil, venue: String = "",
         doi: String? = nil, arxivID: String? = nil, abstract: String? = nil, citationCount: Int? = nil,
         oaURL: String? = nil, htmlURL: String? = nil, channel: ResearchLiteratureChannel = .l1,
         state: String = "discovered", core: Bool = false, assistID: String? = nil,
         wikiPath: String? = nil, rawPath: String? = nil, extractedPath: String? = nil,
         codeURL: String? = nil, note: String = "") {
        self.paperID = paperID
        self.title = title
        self.authors = authors
        self.year = year
        self.venue = venue
        self.doi = doi
        self.arxivID = arxivID
        self.abstract = abstract
        self.citationCount = citationCount
        self.oaURL = oaURL
        self.htmlURL = htmlURL
        self.channel = channel
        self.state = state
        self.core = core
        self.assistID = assistID
        self.wikiPath = wikiPath
        self.rawPath = rawPath
        self.extractedPath = extractedPath
        self.codeURL = codeURL
        self.note = note
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paperID = try c.decodeIfPresent(String.self, forKey: .paperID) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? paperID
        authors = try c.decodeIfPresent([String].self, forKey: .authors) ?? []
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        venue = try c.decodeIfPresent(String.self, forKey: .venue) ?? ""
        doi = try c.decodeIfPresent(String.self, forKey: .doi)
        arxivID = try c.decodeIfPresent(String.self, forKey: .arxivID)
        abstract = try c.decodeIfPresent(String.self, forKey: .abstract)
        citationCount = try c.decodeIfPresent(Int.self, forKey: .citationCount)
        oaURL = try c.decodeIfPresent(String.self, forKey: .oaURL)
        htmlURL = try c.decodeIfPresent(String.self, forKey: .htmlURL)
        channel = try c.decodeIfPresent(ResearchLiteratureChannel.self, forKey: .channel) ?? .l1
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "discovered"
        core = try c.decodeIfPresent(Bool.self, forKey: .core) ?? false
        assistID = try c.decodeIfPresent(String.self, forKey: .assistID)
        wikiPath = try c.decodeIfPresent(String.self, forKey: .wikiPath)
        rawPath = try c.decodeIfPresent(String.self, forKey: .rawPath)
        extractedPath = try c.decodeIfPresent(String.self, forKey: .extractedPath)
        codeURL = try c.decodeIfPresent(String.self, forKey: .codeURL)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }

    var preferredDocPath: String? {
        [wikiPath, extractedPath, rawPath].compactMap { $0 }.first { !$0.isEmpty }
    }

    var isIndexedOrReady: Bool {
        state == "indexed_wiki" || state == "card_extracted" || state == "verified_ok"
    }

    var isWaitingAbleSci: Bool {
        state == "waiting_ablesci" || (channel == .l2 && state == "acquiring")
    }
}

/// 容错解码辅助：在异构字典/数组中跳过非预期类型而不中断整份看板加载。
private struct ResearchAnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}

private struct ResearchAnySkip: Decodable {
    init(from decoder: Decoder) throws {
        if let c = try? decoder.singleValueContainer() {
            if c.decodeNil() { return }
            if (try? c.decode(Bool.self)) != nil { return }
            if (try? c.decode(Double.self)) != nil { return }
            if (try? c.decode(String.self)) != nil { return }
        }
        if var a = try? decoder.unkeyedContainer() {
            while !a.isAtEnd { _ = try? a.decode(ResearchAnySkip.self) }
            return
        }
        if let d = try? decoder.container(keyedBy: ResearchAnyCodingKey.self) {
            for k in d.allKeys { _ = try? d.decode(ResearchAnySkip.self, forKey: k) }
        }
    }
}

private struct ResearchLossyNumber: Decodable {
    let value: Double?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() || (try? c.decode(Bool.self)) != nil {
            value = nil
        } else if let d = try? c.decode(Double.self), d.isFinite {
            value = d
        } else if let i = try? c.decode(Int.self) {
            value = Double(i)
        } else if let s = try? c.decode(String.self),
                  let parsed = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed.isFinite {
            value = parsed
        } else {
            value = nil
        }
    }
}

private func decodeLossyMetrics<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K
) -> [String: Double] {
    guard let nested = try? container.nestedContainer(keyedBy: ResearchAnyCodingKey.self, forKey: key) else {
        return [:]
    }
    var out: [String: Double] = [:]
    for k in nested.allKeys {
        if let num = (try? nested.decode(ResearchLossyNumber.self, forKey: k))?.value {
            out[k.stringValue] = num
        }
    }
    return out
}

private func decodeLossyArray<K: CodingKey, T: Decodable>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K
) -> [T] {
    guard var unkeyed = try? container.nestedUnkeyedContainer(forKey: key) else { return [] }
    var out: [T] = []
    while !unkeyed.isAtEnd {
        if let item = try? unkeyed.decode(T.self) {
            out.append(item)
        } else {
            _ = try? unkeyed.decode(ResearchAnySkip.self)
        }
    }
    return out
}

/// 过滤训练超参键并格式化核心评测指标，供基线与子集实验行尾展示。
enum ResearchMetricsFormatter {
    private static let nonEvalKeys: Set<String> = [
        "seed", "batch_size", "crop_size", "train_iters", "active_wall_time_sec",
        "wall_time_sec", "elapsed_sec", "params_count", "params_m", "est_total_params_m",
        "total_params", "trainable_params", "epochs", "steps", "iters", "lr",
        "learning_rate", "num_workers", "eval_samples", "train_samples", "num_samples",
        "gpu_mem_mb", "peak_mem_mb",
    ]

    private static let preferredOrder: [String] = [
        "psnr", "ssim", "lpips", "fid", "mse", "mae", "rmse", "auroc", "auprc",
        "f1", "acc", "accuracy", "iou", "miou", "bleu", "rouge", "loss",
    ]

    private static let uppercasedTokens: Set<String> = [
        "psnr", "ssim", "lpips", "fid", "mse", "mae", "rmse", "auroc", "auprc",
        "f1", "acc", "iou", "miou", "bleu", "rouge", "map", "ndcg", "mrr",
    ]

    static func evaluationMetrics(from metrics: [String: Double]) -> [(key: String, value: Double)] {
        let filtered = metrics.filter { !isNonEvaluationKey($0.key) && $0.value.isFinite }
        return filtered.sorted { a, b in
            let pa = priority(of: a.key)
            let pb = priority(of: b.key)
            if pa != pb { return pa < pb }
            return a.key.lowercased() < b.key.lowercased()
        }
    }

    static func formatSummary(_ metrics: [String: Double], limit: Int = 3) -> String {
        let items = evaluationMetrics(from: metrics).prefix(max(1, limit))
        return items.map { "\(displayLabel(for: $0.key)) \(formatNumber($0.value))" }
            .joined(separator: " · ")
    }

    private static func isNonEvaluationKey(_ key: String) -> Bool {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if nonEvalKeys.contains(lower) { return true }
        return lower.hasSuffix("_sec") || lower.hasSuffix("_iters") || lower.hasSuffix("_params")
            || lower.hasSuffix("_params_m") || lower.hasSuffix("_size")
    }

    private static func coreToken(of key: String) -> String {
        var lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["subset_", "val_", "test_", "eval_", "mean_", "avg_"] where lower.hasPrefix(prefix) {
            lower = String(lower.dropFirst(prefix.count))
        }
        return lower
    }

    private static func priority(of key: String) -> Int {
        let token = coreToken(of: key)
        if let exact = preferredOrder.firstIndex(of: token) { return exact }
        if let partial = preferredOrder.firstIndex(where: { token.contains($0) }) { return partial + 100 }
        return 1000
    }

    private static func displayLabel(for key: String) -> String {
        let token = coreToken(of: key)
        if uppercasedTokens.contains(token) { return token.uppercased() }
        return token.split(separator: "_").map { part in
            let s = String(part)
            return uppercasedTokens.contains(s) ? s.uppercased() : s.uppercased()
        }.joined(separator: " ")
    }

    private static func formatNumber(_ value: Double) -> String {
        let mag = abs(value)
        if mag == 0 { return "0" }
        if mag >= 100 { return String(format: "%.1f", value) }
        if mag >= 0.1 { return String(format: "%.2f", value) }
        return String(format: "%.4f", value)
    }
}

struct ResearchBaselineSummary: Codable, Equatable, Sendable {
    var paperID: String
    var title: String
    var codeURL: String?
    var wikiPath: String?
    var branch: String?
    var reproCmd: String?
    var envSummary: String?
    var logPath: String?
    var metrics: [String: Double]
    var status: String
    var reason: String?
    var updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case paperID = "paper_id"
        case title
        case codeURL = "code_url"
        case repoURL = "repo_url"
        case wikiPath = "wiki_path"
        case branch
        case reproCmd = "repro_cmd"
        case envSummary = "env_summary"
        case logPath = "log_path"
        case metrics, status, reason
        case updatedAt = "updated_at"
    }

    init(paperID: String, title: String, codeURL: String? = nil, wikiPath: String? = nil,
         branch: String? = nil, reproCmd: String? = nil, envSummary: String? = nil,
         logPath: String? = nil, metrics: [String: Double] = [:], status: String = "selected",
         reason: String? = nil, updatedAt: String? = nil) {
        self.paperID = paperID
        self.title = title
        self.codeURL = codeURL
        self.wikiPath = wikiPath
        self.branch = branch
        self.reproCmd = reproCmd
        self.envSummary = envSummary
        self.logPath = logPath
        self.metrics = metrics
        self.status = status
        self.reason = reason
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paperID = try c.decodeIfPresent(String.self, forKey: .paperID) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? paperID
        codeURL = try c.decodeIfPresent(String.self, forKey: .codeURL)
            ?? (try c.decodeIfPresent(String.self, forKey: .repoURL))
        wikiPath = try c.decodeIfPresent(String.self, forKey: .wikiPath)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        reproCmd = try c.decodeIfPresent(String.self, forKey: .reproCmd)
        envSummary = try c.decodeIfPresent(String.self, forKey: .envSummary)
        logPath = try c.decodeIfPresent(String.self, forKey: .logPath)
        metrics = decodeLossyMetrics(from: c, forKey: .metrics)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "selected"
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(paperID, forKey: .paperID)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(codeURL, forKey: .codeURL)
        try c.encodeIfPresent(wikiPath, forKey: .wikiPath)
        try c.encodeIfPresent(branch, forKey: .branch)
        try c.encodeIfPresent(reproCmd, forKey: .reproCmd)
        try c.encodeIfPresent(envSummary, forKey: .envSummary)
        try c.encodeIfPresent(logPath, forKey: .logPath)
        try c.encode(metrics, forKey: .metrics)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }

    /// Stage 2 基线复现行状态：非活跃会话绝不显示为运行态。
    func rowState(isSessionActive: Bool) -> ResearchWorkerState {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "reproduced", "done", "verified", "pass": return .done
        case "failed", "error": return .failed
        case "fallback": return .background
        case "reproducing", "running": return isSessionActive ? .working : .waiting
        default: return .waiting
        }
    }
}

struct ResearchLimitationItem: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var flaw: String
    var why: String
    var opportunity: String
    var roundAccepted: Int?
    var verdict: String
    var sourcePapers: [String]

    enum CodingKeys: String, CodingKey {
        case id, title, flaw, why, opportunity
        case roundAccepted = "round_accepted"
        case verdict
        case sourcePapers = "source_papers"
    }

    init(id: String, title: String, flaw: String = "", why: String = "", opportunity: String = "",
         roundAccepted: Int? = nil, verdict: String = "", sourcePapers: [String] = []) {
        self.id = id
        self.title = title
        self.flaw = flaw
        self.why = why
        self.opportunity = opportunity
        self.roundAccepted = roundAccepted
        self.verdict = verdict
        self.sourcePapers = sourcePapers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? id
        flaw = try c.decodeIfPresent(String.self, forKey: .flaw) ?? ""
        why = try c.decodeIfPresent(String.self, forKey: .why) ?? ""
        opportunity = try c.decodeIfPresent(String.self, forKey: .opportunity) ?? ""
        roundAccepted = try c.decodeIfPresent(Int.self, forKey: .roundAccepted)
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict) ?? ""
        sourcePapers = try c.decodeIfPresent([String].self, forKey: .sourcePapers) ?? []
    }
}

struct ResearchLimitationsDocument: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var baselinePaperID: String?
    var rounds: Int
    var verdict: String
    var items: [ResearchLimitationItem]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case baselinePaperID = "baseline_paper_id"
        case rounds, verdict, items
    }

    init(schemaVersion: Int = 1, baselinePaperID: String? = nil, rounds: Int = 0,
         verdict: String = "", items: [ResearchLimitationItem] = []) {
        self.schemaVersion = schemaVersion
        self.baselinePaperID = baselinePaperID
        self.rounds = rounds
        self.verdict = verdict
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        baselinePaperID = try c.decodeIfPresent(String.self, forKey: .baselinePaperID)
        rounds = try c.decodeIfPresent(Int.self, forKey: .rounds) ?? 0
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict) ?? ""
        items = try c.decodeIfPresent([ResearchLimitationItem].self, forKey: .items) ?? []
    }
}

struct ResearchIdeaSummary: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var title: String
    var summary: String
    var addresses: [String]
    var noveltyScore: Double?
    var rank: Int?
    var status: String
    var docPath: String?
    var branch: String?
    var metrics: [String: Double]
    var verdict: String
    var relatedPapers: [String]

    enum CodingKeys: String, CodingKey {
        case id, title, summary, addresses
        case noveltyScore = "novelty_score"
        case rank, status
        case docPath = "doc_path"
        case branch, metrics, verdict
        case relatedPapers = "related_papers"
    }

    init(id: String, title: String, summary: String = "", addresses: [String] = [],
         noveltyScore: Double? = nil, rank: Int? = nil, status: String = "proposed",
         docPath: String? = nil, branch: String? = nil, metrics: [String: Double] = [:],
         verdict: String = "", relatedPapers: [String] = []) {
        self.id = id
        self.title = title
        self.summary = summary
        self.addresses = addresses
        self.noveltyScore = noveltyScore
        self.rank = rank
        self.status = status
        self.docPath = docPath
        self.branch = branch
        self.metrics = metrics
        self.verdict = verdict
        self.relatedPapers = relatedPapers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? id
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        addresses = try c.decodeIfPresent([String].self, forKey: .addresses) ?? []
        noveltyScore = try c.decodeIfPresent(Double.self, forKey: .noveltyScore)
        rank = try c.decodeIfPresent(Int.self, forKey: .rank)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "proposed"
        docPath = try c.decodeIfPresent(String.self, forKey: .docPath)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        metrics = decodeLossyMetrics(from: c, forKey: .metrics)
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict) ?? ""
        relatedPapers = try c.decodeIfPresent([String].self, forKey: .relatedPapers) ?? []
    }

    var normalizedStatus: String {
        status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var normalizedVerdict: String {
        verdict.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 仅已真实进入子集实验分支或已有子集裁决的提案才归入 Stage 2 卡片展示。
    var hasSubsetValidation: Bool {
        if let branch = branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            return true
        }
        let trialTokens: Set<String> = [
            "implementing", "validating", "validated_good", "validated_bad",
            "good", "engineer", "bad", "go", "go_to_full_experiment", "pass", "no_go",
        ]
        return trialTokens.contains(normalizedStatus) || trialTokens.contains(normalizedVerdict)
    }

    /// Stage 1 提案列表状态：未知或备选态归为平静等待，绝不回落为运行中。
    var stage1RowState: ResearchWorkerState {
        let s = normalizedStatus
        if s == "good" || s == "validated_good" || s == "ranked" || s == "selected"
            || s.hasPrefix("recommended") {
            return .done
        }
        if s == "bad" || s == "validated_bad" || s == "rejected" || s == "failed" {
            return .failed
        }
        if s == "engineer" || s == "needs_refinement" {
            return .background
        }
        return .waiting
    }

    /// Stage 2 子集验证状态：非活跃会话时绝不返回运行态。
    func stage2RowState(isSessionActive: Bool) -> ResearchWorkerState {
        let s = normalizedStatus
        let v = normalizedVerdict
        if s == "good" || s == "validated_good" || s == "go" || s == "go_to_full_experiment"
            || s == "pass" || v == "good" || v == "validated_good" || v == "pass" {
            return .done
        }
        if s == "bad" || s == "validated_bad" || s == "failed" || s == "no_go" || v == "bad" {
            return .failed
        }
        if s == "engineer" || s == "needs_refinement" || v == "engineer" {
            return .background
        }
        if s == "implementing" || s == "validating" || s == "running" {
            return isSessionActive ? .working : .waiting
        }
        return .waiting
    }
}

struct ResearchValidationSummary: Codable, Equatable, Sendable {
    var decision: String
    var selectedIdeaID: String?
    var baselineMetrics: [String: Double]
    var bestMetrics: [String: Double]
    var deltaSummary: String
    var roundsCompleted: Int
    var criticVerdict: String
    var specAudit: String
    var reportPath: String?
    var summary: String

    enum CodingKeys: String, CodingKey {
        case decision
        case selectedIdeaID = "selected_idea_id"
        case baselineMetrics = "baseline_metrics"
        case bestMetrics = "best_metrics"
        case deltaSummary = "delta_summary"
        case roundsCompleted = "rounds_completed"
        case criticVerdict = "critic_verdict"
        case specAudit = "spec_audit"
        case reportPath = "report_path"
        case summary
    }

    init(decision: String = "pending", selectedIdeaID: String? = nil,
         baselineMetrics: [String: Double] = [:], bestMetrics: [String: Double] = [:],
         deltaSummary: String = "", roundsCompleted: Int = 0, criticVerdict: String = "",
         specAudit: String = "", reportPath: String? = nil, summary: String = "") {
        self.decision = decision
        self.selectedIdeaID = selectedIdeaID
        self.baselineMetrics = baselineMetrics
        self.bestMetrics = bestMetrics
        self.deltaSummary = deltaSummary
        self.roundsCompleted = roundsCompleted
        self.criticVerdict = criticVerdict
        self.specAudit = specAudit
        self.reportPath = reportPath
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        decision = try c.decodeIfPresent(String.self, forKey: .decision) ?? "pending"
        selectedIdeaID = try c.decodeIfPresent(String.self, forKey: .selectedIdeaID)
        baselineMetrics = decodeLossyMetrics(from: c, forKey: .baselineMetrics)
        bestMetrics = decodeLossyMetrics(from: c, forKey: .bestMetrics)
        deltaSummary = try c.decodeIfPresent(String.self, forKey: .deltaSummary) ?? ""
        roundsCompleted = try c.decodeIfPresent(Int.self, forKey: .roundsCompleted) ?? 0
        criticVerdict = try c.decodeIfPresent(String.self, forKey: .criticVerdict) ?? ""
        specAudit = try c.decodeIfPresent(String.self, forKey: .specAudit) ?? ""
        reportPath = try c.decodeIfPresent(String.self, forKey: .reportPath)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    }

    var normalizedDecision: String {
        decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isGo: Bool {
        let d = normalizedDecision
        return d == "go" || d == "go_to_full_experiment" || d == "pass" || d.hasPrefix("go_")
    }

    var isNoGo: Bool {
        let d = normalizedDecision
        return d == "no_go" || d == "nogo" || d == "reject" || d == "rejected" || d.hasPrefix("no_go_")
    }

    func rowState(isSessionActive: Bool) -> ResearchWorkerState {
        if isGo { return .done }
        if isNoGo { return .failed }
        let d = normalizedDecision
        if d == "needs_refinement" || d == "engineer" { return .background }
        if d == "running" || d == "validating" { return isSessionActive ? .working : .waiting }
        return .waiting
    }

    var displayDecisionBadge: String {
        if isGo {
            let audit = specAudit.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return audit.isEmpty ? "GO" : "GO · \(audit)"
        }
        if isNoGo { return "NO-GO" }
        let d = normalizedDecision
        if d == "needs_refinement" { return "REFINE" }
        return d.isEmpty ? "PENDING" : d.uppercased()
    }
}

struct ResearchBoardSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var runID: String
    var direction: String
    var status: ResearchRunStatus
    var currentStage: ResearchCurrentStage
    var startedAt: String
    var updatedAt: String
    var stages: [String: ResearchStageSummary]
    var activeWorkers: [ResearchWorker]
    var literatureStats: ResearchLiteratureStats
    var literatureItems: [ResearchLiteratureItem]
    var selectedBaseline: ResearchBaselineSummary?
    var ideasSummary: [ResearchIdeaSummary]
    var validationSummary: ResearchValidationSummary?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case runID = "run_id"
        case direction, status
        case currentStage = "current_stage"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case stages
        case activeWorkers = "active_workers"
        case literatureStats = "literature_stats"
        case literatureItems = "literature_items"
        case selectedBaseline = "selected_baseline"
        case ideasSummary = "ideas_summary"
        case validationSummary = "validation_summary"
    }

    init(schemaVersion: Int = ResearchBoardSnapshot.currentSchemaVersion, runID: String, direction: String,
         status: ResearchRunStatus = .running, currentStage: ResearchCurrentStage = .stage0Literature,
         startedAt: String = "", updatedAt: String = "",
         stages: [String: ResearchStageSummary] = [:], activeWorkers: [ResearchWorker] = [],
         literatureStats: ResearchLiteratureStats = ResearchLiteratureStats(),
         literatureItems: [ResearchLiteratureItem] = [], selectedBaseline: ResearchBaselineSummary? = nil,
         ideasSummary: [ResearchIdeaSummary] = [], validationSummary: ResearchValidationSummary? = nil) {
        self.schemaVersion = schemaVersion
        self.runID = runID
        self.direction = direction
        self.status = status
        self.currentStage = currentStage
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.stages = stages
        self.activeWorkers = activeWorkers
        self.literatureStats = literatureStats
        self.literatureItems = literatureItems
        self.selectedBaseline = selectedBaseline
        self.ideasSummary = ideasSummary
        self.validationSummary = validationSummary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        runID = try c.decodeIfPresent(String.self, forKey: .runID) ?? ""
        direction = try c.decodeIfPresent(String.self, forKey: .direction) ?? ""
        status = try c.decodeIfPresent(ResearchRunStatus.self, forKey: .status) ?? .running
        currentStage = try c.decodeIfPresent(ResearchCurrentStage.self, forKey: .currentStage) ?? .stage0Literature
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
        stages = (try? c.decodeIfPresent([String: ResearchStageSummary].self, forKey: .stages)) ?? [:]
        activeWorkers = decodeLossyArray(from: c, forKey: .activeWorkers)
        literatureStats = (try? c.decodeIfPresent(ResearchLiteratureStats.self, forKey: .literatureStats))
            ?? ResearchLiteratureStats()
        literatureItems = decodeLossyArray(from: c, forKey: .literatureItems)
        selectedBaseline = (try? c.decodeIfPresent(ResearchBaselineSummary.self, forKey: .selectedBaseline)) ?? nil
        ideasSummary = decodeLossyArray(from: c, forKey: .ideasSummary)
        validationSummary = (try? c.decodeIfPresent(ResearchValidationSummary.self, forKey: .validationSummary)) ?? nil
    }

    func stageSummary(_ stage: ResearchStageID) -> ResearchStageSummary {
        stages[stage.rawValue] ?? ResearchStageSummary()
    }

    static func initial(runID: String, direction: String, now: Date = Date()) -> ResearchBoardSnapshot {
        let ts = ResearchTimestamp.format(now)
        let trimmed = direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDirection = !trimmed.isEmpty
        return ResearchBoardSnapshot(
            schemaVersion: currentSchemaVersion,
            runID: runID,
            direction: trimmed,
            status: hasDirection ? .running : .paused,
            currentStage: .stage0Literature,
            startedAt: ts,
            updatedAt: ts,
            stages: [
                ResearchStageID.stage0.rawValue: ResearchStageSummary(
                    state: hasDirection ? .running : .pending,
                    summary: hasDirection ? "准备文献检索与精读" : "等待讨论确定科研方向",
                    startedAt: hasDirection ? ts : nil,
                    updatedAt: ts
                ),
                ResearchStageID.stage1.rawValue: ResearchStageSummary(state: .pending, summary: ""),
                ResearchStageID.stage2.rawValue: ResearchStageSummary(state: .pending, summary: ""),
            ],
            activeWorkers: [],
            literatureStats: ResearchLiteratureStats(),
            literatureItems: [],
            selectedBaseline: nil,
            ideasSummary: [],
            validationSummary: nil
        )
    }
}

struct ResearchEvent: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(seq)-\(ts)-\(actor)-\(kind)" }
    var ts: String
    var seq: Int
    var stage: String
    var actor: String
    var kind: String
    var title: String
    var detail: String
    var verdict: String
    var artifacts: [String]

    init(ts: String, seq: Int, stage: String, actor: String, kind: String,
         title: String, detail: String = "", verdict: String = "", artifacts: [String] = []) {
        self.ts = ts
        self.seq = seq
        self.stage = stage
        self.actor = actor
        self.kind = kind
        self.title = title
        self.detail = detail
        self.verdict = verdict
        self.artifacts = artifacts
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ts = try c.decodeIfPresent(String.self, forKey: .ts) ?? ""
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0
        stage = try c.decodeIfPresent(String.self, forKey: .stage) ?? "system"
        actor = try c.decodeIfPresent(String.self, forKey: .actor) ?? "coordinator"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        verdict = try c.decodeIfPresent(String.self, forKey: .verdict) ?? ""
        artifacts = try c.decodeIfPresent([String].self, forKey: .artifacts) ?? []
    }
}

struct ResearchMemberDetail: Identifiable, Equatable, Sendable {
    let id: String
    let runID: String
    let name: String
    let role: String
    let stage: String
    let state: ResearchWorkerState
    let assignment: String
    let latestOutput: String
    let startedAt: String?
    let updatedAt: String?
    let primaryDocPath: String?
    let artifactPaths: [String]
    let traceEvents: [ResearchEvent]

    var isCoordinator: Bool { id == ResearchMemberDetail.coordinatorID }
    static let coordinatorID = "coordinator"
}

/// 实时画布节点投影，同时支持转为通用 DispatchGraph。
struct ResearchCanvasNode: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case coordinator
        case worker
        case backgroundWatcher
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String
    let tail: String?
    let state: ResearchWorkerState
    let edgeStyle: DispatchEdge.Style
}

struct ResearchCanvasGraph: Equatable, Sendable {
    let summary: String
    let groupTitle: String
    let hub: ResearchCanvasNode
    let workers: [ResearchCanvasNode]
    let backgroundWatchers: [ResearchCanvasNode]

    var allNodes: [ResearchCanvasNode] { [hub] + workers + backgroundWatchers }

    /// 投影为首页画布通用的 DispatchGraph，便于复用布局与动效原语。
    func asDispatchGraph() -> DispatchGraph {
        func mapStatus(_ state: ResearchWorkerState) -> DispatchNode.Status {
            switch state {
            case .working: return .running
            case .background: return .waiting
            case .waiting, .done, .failed: return .idle
            }
        }

        var hubNode = DispatchNode(id: .main, kind: .main, status: mapStatus(hub.state),
                                   title: hub.title, step: hub.subtitle)
        hubNode.dispatched = workers.count + backgroundWatchers.count

        var rows: [[DispatchNode]] = []
        var edges: [DispatchEdge] = []
        for node in workers + backgroundWatchers {
            let id = DispatchNode.ID.ticket(node.id)
            let dispatchNode = DispatchNode(
                id: id,
                kind: .ticket,
                status: mapStatus(node.state),
                title: node.title,
                step: node.tail ?? node.subtitle,
                waitingFor: node.kind == .backgroundWatcher ? node.subtitle : nil
            )
            rows.append([dispatchNode])
            edges.append(DispatchEdge(from: .main, to: id, style: node.edgeStyle))
        }
        let group = DispatchGroup(id: .all, rows: rows, externals: [])
        return DispatchGraph(hub: [hubNode], groups: group.isEmpty ? [] : [group], edges: edges)
    }
}

private struct ResearchCandidatesEnvelope: Decodable {
    var items: [ResearchLiteratureItem]

    enum CodingKeys: String, CodingKey { case items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([ResearchLiteratureItem].self, forKey: .items) ?? []
    }
}

private struct ResearchNoveltyEnvelope: Decodable {
    var items: [ResearchIdeaSummary]

    enum CodingKeys: String, CodingKey { case items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([ResearchIdeaSummary].self, forKey: .items) ?? []
    }
}

enum ResearchTimestamp {
    static func format(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    static func parse(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    static func shortTime(_ iso: String) -> String {
        guard let date = parse(iso) else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// 单个科研运行的实时状态仓库，监听目录变更并聚合板面、事件流与阶段产物。
@MainActor
final class ResearchRunStore: ObservableObject {
    let paths: ResearchRunPaths
    var runID: String { paths.runID }

    @Published private(set) var board: ResearchBoardSnapshot
    @Published private(set) var events: [ResearchEvent] = []
    @Published private(set) var candidates: [ResearchLiteratureItem] = []
    @Published private(set) var limitationsDoc: ResearchLimitationsDocument = ResearchLimitationsDocument()
    @Published private(set) var noveltyRanking: [ResearchIdeaSummary] = []
    @Published private(set) var baselineReport: ResearchBaselineSummary?
    @Published private(set) var lastLoadedAt: Date?

    private var watcher: FolderWatcher?

    init(paths: ResearchRunPaths, direction: String = "", watch: Bool = true) {
        self.paths = paths
        self.board = ResearchBoardSnapshot.initial(runID: paths.runID, direction: direction)
        reload()
        if watch { startWatching() }
    }

    convenience init(runID: String, root: URL? = nil, direction: String = "", watch: Bool = true) {
        self.init(paths: ResearchRunPaths(runID: runID, root: root), direction: direction, watch: watch)
    }

    deinit {
        watcher = nil
    }

    /// 创建独立运行目录并原子写入初始看板快照与首条事件记录。
    static func createRun(direction: String, runID: String? = nil, root: URL? = nil,
                          watch: Bool = true, now: Date = Date()) throws -> ResearchRunStore {
        let trimmed = direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = runID ?? ResearchRunPaths.makeRunID(direction: trimmed, date: now)
        let paths = ResearchRunPaths(runID: resolvedID, root: root)
        let fm = FileManager.default
        for dir in [paths.runDirectory, paths.inboxDirectory, paths.rawLiteratureDirectory,
                    paths.ideasDirectory, paths.trialsDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let initialBoard = ResearchBoardSnapshot.initial(runID: resolvedID, direction: trimmed, now: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let boardData = try encoder.encode(initialBoard)
        let initEvent = ResearchEvent(
            ts: initialBoard.startedAt,
            seq: 1,
            stage: "system",
            actor: ResearchMemberDetail.coordinatorID,
            kind: "run_initialized",
            title: trimmed.isEmpty ? "创建科研工作区" : "初始化科研工作区",
            detail: trimmed.isEmpty ? "等待讨论确定科研方向" : trimmed,
            verdict: "",
            artifacts: ["board.json"]
        )
        try withBoardLock(at: paths.lockFile) {
            try boardData.write(to: paths.boardFile, options: .atomic)
            try writeEventLine(initEvent, to: paths.eventsFile)
        }
        return ResearchRunStore(paths: paths, direction: trimmed, watch: watch)
    }

    static func discoverRunIDs(root: URL? = nil, fileManager: FileManager = .default) -> [String] {
        discoverRestorableRuns(root: root, fileManager: fileManager).map(\.paths.runID)
    }

    /// 扫描运行根目录中有效且未归档的科研课题，按看板更新时间降序返回。
    static func discoverRestorableRuns(
        root: URL? = nil,
        fileManager: FileManager = .default
    ) -> [(paths: ResearchRunPaths, board: ResearchBoardSnapshot, meta: ResearchSessionMeta?, sortDate: Date)] {
        let base = (root ?? ResearchRunPaths.defaultRoot).standardizedFileURL
        guard let entries = try? fileManager.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let decoder = JSONDecoder()
        var found: [(paths: ResearchRunPaths, board: ResearchBoardSnapshot, meta: ResearchSessionMeta?, sortDate: Date)] = []
        for entry in entries {
            let paths = ResearchRunPaths(runID: entry.lastPathComponent, root: base)
            guard let boardData = try? Data(contentsOf: paths.boardFile),
                  let board = try? decoder.decode(ResearchBoardSnapshot.self, from: boardData) else { continue }
            let meta = loadSessionMeta(at: paths, decoder: decoder)
            if meta?.archived == true { continue }
            let mtime = (try? paths.boardFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let sortDate = ResearchTimestamp.parse(board.updatedAt)
                ?? ResearchTimestamp.parse(board.startedAt)
                ?? mtime
            found.append((paths, board, meta, sortDate))
        }
        return found.sorted { a, b in
            a.sortDate != b.sortDate ? a.sortDate > b.sortDate : a.paths.runID > b.paths.runID
        }
    }

    static func loadSessionMeta(at paths: ResearchRunPaths, decoder: JSONDecoder = JSONDecoder()) -> ResearchSessionMeta? {
        guard let data = try? Data(contentsOf: paths.sessionMetaFile) else { return nil }
        return try? decoder.decode(ResearchSessionMeta.self, from: data)
    }

    func loadSessionMeta() -> ResearchSessionMeta? {
        Self.loadSessionMeta(at: paths)
    }

    /// 原子更新课题会话元数据，独立存放以保持与 Python 看板工具的契约隔离。
    @discardableResult
    func updateSessionMeta(now: Date = Date(), _ mutate: (inout ResearchSessionMeta) -> Void) throws -> ResearchSessionMeta {
        try FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)
        return try Self.withBoardLock(at: paths.lockFile) {
            var meta = Self.loadSessionMeta(at: paths) ?? ResearchSessionMeta()
            mutate(&meta)
            meta.updatedAt = ResearchTimestamp.format(now)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(meta)
            try data.write(to: paths.sessionMetaFile, options: .atomic)
            return meta
        }
    }

    var lastUpdatedDate: Date {
        if let parsed = ResearchTimestamp.parse(board.updatedAt) ?? ResearchTimestamp.parse(board.startedAt) {
            return parsed
        }
        return (try? paths.boardFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }

    func startWatching() {
        guard watcher == nil else { return }
        let dir = paths.runDirectory
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        watcher = FolderWatcher(path: dir.path) { [weak self] _ in
            self?.reload()
        }
    }

    func stopWatching() {
        watcher = nil
    }

    func reload() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: paths.boardFile),
           let decoded = try? decoder.decode(ResearchBoardSnapshot.self, from: data) {
            board = decoded
        }
        events = Self.loadEvents(from: paths.eventsFile, decoder: decoder)

        if let data = try? Data(contentsOf: paths.candidatesFile),
           let env = try? decoder.decode(ResearchCandidatesEnvelope.self, from: data) {
            candidates = env.items
        } else {
            candidates = []
        }

        if let data = try? Data(contentsOf: paths.limitationsFile),
           let doc = try? decoder.decode(ResearchLimitationsDocument.self, from: data) {
            limitationsDoc = doc
        } else {
            limitationsDoc = ResearchLimitationsDocument()
        }

        if let data = try? Data(contentsOf: paths.noveltyRankingFile),
           let env = try? decoder.decode(ResearchNoveltyEnvelope.self, from: data) {
            noveltyRanking = env.items
        } else {
            noveltyRanking = []
        }

        if let data = try? Data(contentsOf: paths.baselineReportFile),
           let report = try? decoder.decode(ResearchBaselineSummary.self, from: data) {
            baselineReport = report
        } else {
            baselineReport = nil
        }
        lastLoadedAt = Date()
    }

    /// 拷入用户拖入的本机 PDF 至 inbox 目录并追加事件记录，避免与外部进程竞争改写快照。
    @discardableResult
    func ingestLocalPDF(url sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.inboxDirectory, withIntermediateDirectories: true)
        let dest = Self.uniqueDestinationURL(for: sourceURL.lastPathComponent, in: paths.inboxDirectory, fileManager: fm)
        try fm.copyItem(at: sourceURL, to: dest)
        try appendEvent(
            stage: ResearchStageID.stage0.rawValue,
            actor: "user",
            kind: "paper_acquired",
            title: "上传本机文献",
            detail: dest.lastPathComponent,
            artifacts: ["inbox/\(dest.lastPathComponent)"]
        )
        return dest
    }

    /// 空方向会话收到首条用户消息时，加锁补填研究方向并切入运行态。
    @discardableResult
    func promoteDirectionIfEmpty(_ rawMessage: String, now: Date = Date()) throws -> String? {
        let direction = Self.conciseDirection(from: rawMessage)
        guard !direction.isEmpty else { return nil }
        let updated: Bool = try Self.withBoardLock(at: paths.lockFile) {
            let decoder = JSONDecoder()
            var snapshot = (try? Data(contentsOf: paths.boardFile))
                .flatMap { try? decoder.decode(ResearchBoardSnapshot.self, from: $0) }
                ?? board
            guard snapshot.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let ts = ResearchTimestamp.format(now)
            snapshot.direction = direction
            snapshot.status = .running
            snapshot.updatedAt = ts
            var stage0 = snapshot.stageSummary(.stage0)
            if stage0.state == .pending {
                stage0.state = .running
                stage0.startedAt = stage0.startedAt ?? ts
            }
            if stage0.summary.isEmpty || stage0.summary == "等待讨论确定科研方向" {
                stage0.summary = "正在讨论研究方向与切入点"
            }
            stage0.updatedAt = ts
            snapshot.stages[ResearchStageID.stage0.rawValue] = stage0
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: paths.boardFile, options: .atomic)
            return true
        }
        if updated { reload() }
        return updated ? direction : nil
    }

    static func conciseDirection(from raw: String, limit: Int = 80) -> String {
        let firstLine = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        return String(firstLine.prefix(limit))
    }

    static func conciseTitle(from raw: String) -> String {
        conciseDirection(from: raw, limit: 28)
    }

    /// 中断或异常结束时在锁内将运行态降为暂停，收敛陈旧工作节点并记入事件流。
    @discardableResult
    func markTurnInterrupted(reason: String, now: Date = Date()) throws -> ResearchEvent {
        try FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)
        let event = try Self.withBoardLock(at: paths.lockFile) { () -> ResearchEvent in
            let decoder = JSONDecoder()
            var snapshot = (try? Data(contentsOf: paths.boardFile))
                .flatMap { try? decoder.decode(ResearchBoardSnapshot.self, from: $0) }
                ?? board
            let ts = ResearchTimestamp.format(now)
            var mutated = false
            if snapshot.status == .running {
                snapshot.status = .paused
                mutated = true
            }
            for idx in snapshot.activeWorkers.indices where snapshot.activeWorkers[idx].state == .working {
                snapshot.activeWorkers[idx].state = .waiting
                snapshot.activeWorkers[idx].updatedAt = ts
                mutated = true
            }
            if mutated {
                snapshot.updatedAt = ts
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(snapshot)
                try data.write(to: paths.boardFile, options: .atomic)
            }
            let currentMax = Self.loadEvents(from: paths.eventsFile, decoder: decoder).map(\.seq).max() ?? 0
            let next = ResearchEvent(
                ts: ts,
                seq: currentMax + 1,
                stage: (snapshot.currentStage.activeStageID ?? .stage2).rawValue,
                actor: ResearchMemberDetail.coordinatorID,
                kind: "turn_interrupted",
                title: "主控回合中断",
                detail: reason,
                verdict: "paused",
                artifacts: []
            )
            try Self.writeEventLine(next, to: paths.eventsFile)
            return next
        }
        reload()
        return event
    }

    /// 用户在已暂停且已有方向的课题里续发消息时，将看板状态恢复为运行中。
    func markRunningIfPaused(now: Date = Date()) throws {
        let updated: Bool = try Self.withBoardLock(at: paths.lockFile) {
            let decoder = JSONDecoder()
            var snapshot = (try? Data(contentsOf: paths.boardFile))
                .flatMap { try? decoder.decode(ResearchBoardSnapshot.self, from: $0) }
                ?? board
            guard snapshot.status == .paused,
                  !snapshot.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let ts = ResearchTimestamp.format(now)
            snapshot.status = .running
            snapshot.updatedAt = ts
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: paths.boardFile, options: .atomic)
            return true
        }
        if updated { reload() }
    }

    @discardableResult
    func appendEvent(stage: String, actor: String, kind: String, title: String,
                     detail: String = "", verdict: String = "", artifacts: [String] = [],
                     now: Date = Date()) throws -> ResearchEvent {
        try FileManager.default.createDirectory(at: paths.runDirectory, withIntermediateDirectories: true)
        let event = try Self.withBoardLock(at: paths.lockFile) { () -> ResearchEvent in
            let currentMax = Self.loadEvents(from: paths.eventsFile, decoder: JSONDecoder()).map(\.seq).max() ?? 0
            let next = ResearchEvent(
                ts: ResearchTimestamp.format(now),
                seq: currentMax + 1,
                stage: stage,
                actor: actor,
                kind: kind,
                title: title,
                detail: detail,
                verdict: verdict,
                artifacts: artifacts
            )
            try Self.writeEventLine(next, to: paths.eventsFile)
            return next
        }
        reload()
        return event
    }

    // MARK: - 聚合查询（供主工作区与右侧详情面板消费）

    var activeStageID: ResearchStageID {
        if board.status == .completed || board.currentStage == .completed || board.validationSummary?.isGo == true {
            return .stage2
        }
        return board.currentStage.activeStageID ?? .stage2
    }

    var hasActiveBackgroundWorkers: Bool {
        guard board.status == .running else { return false }
        return board.activeWorkers.contains { $0.state.isActive }
    }

    var literatureItems: [ResearchLiteratureItem] {
        var byID: [String: ResearchLiteratureItem] = [:]
        var order: [String] = []
        for item in board.literatureItems {
            byID[item.paperID] = item
            order.append(item.paperID)
        }
        for item in candidates {
            if var existing = byID[item.paperID] {
                if existing.authors.isEmpty { existing.authors = item.authors }
                if existing.doi == nil { existing.doi = item.doi }
                if existing.arxivID == nil { existing.arxivID = item.arxivID }
                if existing.wikiPath == nil { existing.wikiPath = item.wikiPath }
                if existing.rawPath == nil { existing.rawPath = item.rawPath }
                if existing.extractedPath == nil { existing.extractedPath = item.extractedPath }
                if existing.codeURL == nil { existing.codeURL = item.codeURL }
                if existing.assistID == nil { existing.assistID = item.assistID }
                byID[item.paperID] = existing
            } else {
                byID[item.paperID] = item
                order.append(item.paperID)
            }
        }
        return order.compactMap { byID[$0] }
    }

    var limitations: [ResearchLimitationItem] { limitationsDoc.items }

    var rankedIdeas: [ResearchIdeaSummary] {
        var byID: [String: ResearchIdeaSummary] = [:]
        var order: [String] = []
        for item in board.ideasSummary {
            byID[item.id] = item
            order.append(item.id)
        }
        for item in noveltyRanking {
            if var existing = byID[item.id] {
                if existing.summary.isEmpty { existing.summary = item.summary }
                if existing.addresses.isEmpty { existing.addresses = item.addresses }
                if existing.noveltyScore == nil { existing.noveltyScore = item.noveltyScore }
                if existing.rank == nil { existing.rank = item.rank }
                if existing.docPath == nil { existing.docPath = item.docPath }
                if existing.relatedPapers.isEmpty { existing.relatedPapers = item.relatedPapers }
                byID[item.id] = existing
            } else {
                byID[item.id] = item
                order.append(item.id)
            }
        }
        return order.compactMap { byID[$0] }.sorted { a, b in
            switch (a.rank, b.rank) {
            case let (ra?, rb?) where ra != rb: return ra < rb
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let sa = a.noveltyScore ?? -1
                let sb = b.noveltyScore ?? -1
                if sa != sb { return sa > sb }
                return a.id < b.id
            }
        }
    }

    var effectiveBaseline: ResearchBaselineSummary? {
        baselineReport ?? board.selectedBaseline
    }

    var members: [ResearchMemberDetail] {
        members(
            isBusy: board.status == .running,
            isDormant: false,
            hasBackgroundExec: board.activeWorkers.contains { $0.state == .background }
        )
    }

    /// 结合会话实时运行态推导成员名册，休眠或空闲时将陈旧运行态降级为等待。
    func members(isBusy: Bool, isDormant: Bool, hasBackgroundExec: Bool = false) -> [ResearchMemberDetail] {
        var result: [ResearchMemberDetail] = []
        var seen: Set<String> = []

        let coordEvents = eventsForMember(ResearchMemberDetail.coordinatorID)
        let coordState = effectiveCoordinatorState(isBusy: isBusy, isDormant: isDormant)
        let stageInfo = board.stageSummary(activeStageID)
        let coordArtifacts = uniqueArtifacts(primary: board.validationSummary?.reportPath, events: coordEvents)
        let coordDetail = ResearchMemberDetail(
            id: ResearchMemberDetail.coordinatorID,
            runID: runID,
            name: ResearchMemberDetail.coordinatorID,
            role: "\(activeStageID.shortTag) · 主控",
            stage: activeStageID.rawValue,
            state: coordState,
            assignment: stageInfo.summary.isEmpty ? (board.direction.isEmpty ? "等待讨论确定科研方向" : board.direction) : stageInfo.summary,
            latestOutput: coordEvents.last.map { $0.detail.isEmpty ? $0.title : $0.detail }
                ?? (board.direction.isEmpty ? "等待与用户讨论并确定研究方向" : board.direction),
            startedAt: board.startedAt,
            updatedAt: board.updatedAt,
            primaryDocPath: coordArtifacts.first,
            artifactPaths: coordArtifacts,
            traceEvents: coordEvents
        )
        result.append(coordDetail)
        seen.insert(ResearchMemberDetail.coordinatorID)

        for worker in board.activeWorkers where !seen.contains(worker.id) {
            seen.insert(worker.id)
            let memberEvents = eventsForMember(worker.id)
            let artifacts = uniqueArtifacts(primary: worker.docRef, events: memberEvents)
            let output = !worker.detail.isEmpty
                ? worker.detail
                : (memberEvents.last.map { $0.detail.isEmpty ? $0.title : $0.detail } ?? worker.target)
            let state = effectiveWorkerState(worker, isBusy: isBusy, isDormant: isDormant,
                                             hasBackgroundExec: hasBackgroundExec)
            result.append(ResearchMemberDetail(
                id: worker.id,
                runID: runID,
                name: worker.id,
                role: worker.role.isEmpty ? "Worker" : worker.role,
                stage: worker.stage,
                state: state,
                assignment: worker.target,
                latestOutput: output,
                startedAt: worker.startedAt,
                updatedAt: worker.updatedAt,
                primaryDocPath: worker.docRef ?? artifacts.first,
                artifactPaths: artifacts,
                traceEvents: memberEvents
            ))
        }

        for event in events {
            let actor = event.actor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !actor.isEmpty, actor != "user", actor != "system", !seen.contains(actor) else { continue }
            seen.insert(actor)
            let memberEvents = eventsForMember(actor)
            let artifacts = uniqueArtifacts(primary: nil, events: memberEvents)
            let last = memberEvents.last
            result.append(ResearchMemberDetail(
                id: actor,
                runID: runID,
                name: actor,
                role: actor.contains("watch") ? "后台进程" : "成员",
                stage: last?.stage ?? activeStageID.rawValue,
                state: .done,
                assignment: last?.title ?? "",
                latestOutput: last.map { $0.detail.isEmpty ? $0.title : $0.detail } ?? "",
                startedAt: memberEvents.first?.ts,
                updatedAt: last?.ts,
                primaryDocPath: artifacts.first,
                artifactPaths: artifacts,
                traceEvents: memberEvents
            ))
        }
        return result
    }

    func memberDetail(for memberID: String) -> ResearchMemberDetail? {
        members.first { $0.id == memberID }
    }

    func memberDetail(for memberID: String, isBusy: Bool, isDormant: Bool,
                      hasBackgroundExec: Bool = false) -> ResearchMemberDetail? {
        members(isBusy: isBusy, isDormant: isDormant, hasBackgroundExec: hasBackgroundExec)
            .first { $0.id == memberID }
    }

    var canvasGraph: ResearchCanvasGraph {
        canvasGraph(
            isBusy: board.status == .running,
            isDormant: false,
            hasBackgroundExec: board.activeWorkers.contains { $0.state == .background }
        )
    }

    /// 结合会话实时运行态投影画布，确保休眠、空闲或中断态不误显蓝光运行态。
    func canvasGraph(isBusy: Bool, isDormant: Bool, hasBackgroundExec: Bool = false) -> ResearchCanvasGraph {
        let stage = activeStageID
        let stageInfo = board.stageSummary(stage)
        let liveTurnActive = !isDormant && isBusy
        let coordState = effectiveCoordinatorState(isBusy: isBusy, isDormant: isDormant)
        let isPausedOrIdleRun = (board.status == .running || board.status == .paused) && !liveTurnActive
        let hubSubtitle: String = {
            if isPausedOrIdleRun {
                if board.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "\(stage.shortTag) · 等待讨论确定科研方向"
                }
                if !isDormant && hasBackgroundExec {
                    return "\(stage.shortTag) · 后台任务监听中"
                }
                return "\(stage.shortTag) · 已暂停 · 发送消息即可续跑"
            }
            return stageInfo.summary.isEmpty
                ? "\(stage.shortTag) · \(stage.title)"
                : "\(stage.shortTag) · \(stageInfo.summary)"
        }()
        let hub = ResearchCanvasNode(
            id: ResearchMemberDetail.coordinatorID,
            kind: .coordinator,
            title: "Coordinator",
            subtitle: hubSubtitle,
            tail: nil,
            state: coordState,
            edgeStyle: .resting
        )

        var workers: [ResearchCanvasNode] = []
        var bgWatchers: [ResearchCanvasNode] = []
        for worker in board.activeWorkers {
            let isBg = worker.state == .background || worker.id.lowercased().contains("watch")
            let state = effectiveWorkerState(worker, isBusy: isBusy, isDormant: isDormant,
                                             hasBackgroundExec: hasBackgroundExec)
            let edgeStyle: DispatchEdge.Style = {
                switch state {
                case .working: return .flowing
                case .background: return .waiting
                case .waiting, .done, .failed: return .resting
                }
            }()
            let node = ResearchCanvasNode(
                id: worker.id,
                kind: isBg ? .backgroundWatcher : .worker,
                title: worker.id,
                subtitle: worker.role.isEmpty ? worker.target : worker.role,
                tail: worker.detail.isEmpty ? worker.target : worker.detail,
                state: state,
                edgeStyle: edgeStyle
            )
            if isBg { bgWatchers.append(node) } else { workers.append(node) }
        }

        let runningCount = workers.filter { $0.state == .working }.count
        let bgCount = bgWatchers.filter { $0.state == .background || $0.state == .working }.count
        var parts: [String] = []
        if runningCount > 0 { parts.append("\(runningCount) 个子智能体在跑") }
        if bgCount > 0 { parts.append("\(bgCount) 个后台监听") }
        let summaryText: String
        if !parts.isEmpty {
            summaryText = parts.joined(separator: " · ")
        } else if board.status == .completed {
            summaryText = "小验证闭环完成"
        } else if isPausedOrIdleRun, !board.direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            summaryText = "已暂停 · 发送消息即可续跑"
        } else {
            summaryText = stageInfo.summary
        }

        return ResearchCanvasGraph(
            summary: summaryText,
            groupTitle: stage.canvasGroupTitle,
            hub: hub,
            workers: workers,
            backgroundWatchers: bgWatchers
        )
    }

    private func effectiveCoordinatorState(isBusy: Bool, isDormant: Bool) -> ResearchWorkerState {
        let liveTurn = !isDormant && isBusy
        switch board.status {
        case .completed: return .done
        case .failed: return .failed
        case .running, .paused: return liveTurn ? .working : .waiting
        }
    }

    private func effectiveWorkerState(_ worker: ResearchWorker, isBusy: Bool, isDormant: Bool,
                                      hasBackgroundExec: Bool) -> ResearchWorkerState {
        if board.status == .completed {
            return worker.state == .failed ? .failed : .done
        }
        if board.status == .failed {
            return worker.state.isActive ? .waiting : worker.state
        }
        let liveTurn = !isDormant && isBusy
        switch worker.state {
        case .working:
            return liveTurn ? .working : .waiting
        case .background:
            return (!isDormant && (liveTurn || hasBackgroundExec)) ? .background : .waiting
        case .waiting, .done, .failed:
            return worker.state
        }
    }

    func elapsedText(now: Date = Date()) -> String {
        guard let start = ResearchTimestamp.parse(board.startedAt) else { return "0m" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    func resolveArtifactURL(_ ref: String) -> URL? {
        paths.resolveArtifactURL(ref)
    }

    // MARK: - 内部读写辅助

    private func eventsForMember(_ memberID: String) -> [ResearchEvent] {
        let needle = "@\(memberID)"
        return events.filter {
            $0.actor == memberID || $0.title.contains(needle) || $0.detail.contains(needle)
        }
    }

    private func uniqueArtifacts(primary: String?, events: [ResearchEvent]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        let candidates = ([primary].compactMap { $0 }) + events.flatMap(\.artifacts)
        for item in candidates {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func loadEvents(from url: URL, decoder: JSONDecoder) -> [ResearchEvent] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [ResearchEvent] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
                  let event = try? decoder.decode(ResearchEvent.self, from: data) else { continue }
            out.append(event)
        }
        return out
    }

    /// 与 Python 看板工具共用独占文件锁，序列化跨进程写入与事件序号分配。
    private static func withBoardLock<T>(at lockURL: URL, _ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private static func writeEventLine(_ event: ResearchEvent, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(event)
        line.append(0x0A)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        try line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        _ = Darwin.fsync(fd)
    }

    private static func uniqueDestinationURL(for fileName: String, in directory: URL,
                                             fileManager: FileManager) -> URL {
        let cleanName = fileName.isEmpty ? "upload.pdf" : fileName
        let candidate = directory.appendingPathComponent(cleanName)
        guard fileManager.fileExists(atPath: candidate.path) else { return candidate }
        let base = (cleanName as NSString).deletingPathExtension
        let ext = (cleanName as NSString).pathExtension
        for index in 2...999 {
            let suffixed = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            let next = directory.appendingPathComponent(suffixed)
            if !fileManager.fileExists(atPath: next.path) { return next }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(cleanName)")
    }
}

/// 科研会话的桌面端元数据，独立于看板快照存放以兼容 Python 工具。
struct ResearchSessionMeta: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var threadID: String?
    var customTitle: String?
    var archived: Bool
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case threadID = "thread_id"
        case customTitle = "custom_title"
        case archived
        case updatedAt = "updated_at"
    }

    init(schemaVersion: Int = 1, threadID: String? = nil, customTitle: String? = nil,
         archived: Bool = false, updatedAt: String = ResearchTimestamp.format()) {
        self.schemaVersion = schemaVersion
        self.threadID = threadID
        self.customTitle = customTitle
        self.archived = archived
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        threadID = try c.decodeIfPresent(String.self, forKey: .threadID)
        customTitle = try c.decodeIfPresent(String.self, forKey: .customTitle)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }
}

/// 组装科研主控首轮启动提示词，绑定独立运行目录与脚本工具入口。
enum ResearchPromptBuilder {
    static func openingPrompt(direction: String, paths: ResearchRunPaths) -> String {
        let toolsRoot = AppPaths.toolsRoot()?.appendingPathComponent("research").path
            ?? "app-desktop/tools/research"
        let coordinatorPrompt = AppPaths.toolScript("research/prompts/coordinator.md")
            ?? "\(toolsRoot)/prompts/coordinator.md"
        return """
        启动自主科研工作流（Stage 0 文献获取与并行精读 → Stage 1 局限深挖与创新查新 → Stage 2a/2b 子集复现与小验证闭环）。

        - 研究方向：\(direction)
        - Run ID：\(paths.runID)
        - 独立运行目录：\(paths.runDirectory.path)
        - 主控指令文档（请先读取并严格遵循）：\(coordinatorPrompt)
        - 科研工具脚本目录：\(toolsRoot)（含 `research_board.py`、`research_literature.py`、`research_ablesci_watch.py`、`research_wiki.py` 与各阶段 prompt）

        硬约束：
        1. 全程端到端自主推进，不预埋固定的人工审批卡点；所有敏感动作遵循当前会话权限档。
        2. 禁止直接手改 `board.json` 或 `events.jsonl`，每个阶段切换、子智能体派发/完成、文献入库、裁决与结果均通过 `research_board.py` 原子更新。
        3. 付费核心文献通过科研通发布求助后，严禁使用 `jobs_add` 建定时任务；必须用 `exec_command(background: true)` 挂起 `research_ablesci_watch.py --run-dir \(paths.runDirectory.path)` 零 token 后台监听，主流程继续推进不被阻塞，校验失败绝不自动驳回。
        4. 使用 `multi_agent_v2` 按 Map-Reduce 边界派发子智能体，精读论文按双层模板沉淀至知识库，最终在 `02_subset_validation/go_nogo_report.md` 交付可复现 Go/No-Go 报告。
        """
    }

    /// 裸 `/research` 进入工作区后，首条用户消息携带主控上下文以先讨论定题再自主推进。
    static func discussionPrompt(initialMessage: String, paths: ResearchRunPaths) -> String {
        let toolsRoot = AppPaths.toolsRoot()?.appendingPathComponent("research").path
            ?? "app-desktop/tools/research"
        let coordinatorPrompt = AppPaths.toolScript("research/prompts/coordinator.md")
            ?? "\(toolsRoot)/prompts/coordinator.md"
        return """
        用户通过 `/research` 直接进入了独立科研工作区，正在与主控讨论并明确研究方向。

        - Run ID：\(paths.runID)
        - 独立运行目录：\(paths.runDirectory.path)
        - 主控指令文档（请先读取并严格遵循）：\(coordinatorPrompt)
        - 科研工具脚本目录：\(toolsRoot)（含 `research_board.py`、`research_literature.py`、`research_ablesci_watch.py`、`research_wiki.py` 与各阶段 prompt）

        工作方式与硬约束：
        1. 若用户仍在探讨方向、范围或问题定义，请先自然讨论并帮助收敛清晰可验证的垂直科研方向；若用户已明确方向或直接要求开工，立即进入 Stage 0 → Stage 1 → Stage 2 全流程自主推进（不预埋固定人工审批卡点，遵循当前会话权限档）。
        2. 禁止直接手改 `board.json` 或 `events.jsonl`，方向确立与所有阶段/成员/文献/裁决更新均通过 `research_board.py` 原子写入。
        3. 付费核心文献通过科研通求助后，严禁使用 `jobs_add` 建定时任务；必须用 `exec_command(background: true)` 启动 `research_ablesci_watch.py --run-dir \(paths.runDirectory.path)` 零 token 后台监听，校验失败绝不自动驳回。

        用户首条消息：
        \(initialMessage)
        """
    }
}
