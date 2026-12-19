import Foundation

/// 与内核共享角色和工具归属。策略不可用时关闭岛内工具。
struct IslandToolPolicy: Decodable, Sendable {
    let roles: [String: [String]]
    private(set) var tools: [String: [String]] = [:]
    let internalTools: [String: String]
    private enum CodingKeys: CodingKey {
        case roles, childGroups, mainOnly, interactiveOnly, jobTools, signalTools, internalTools
    }
    private struct Spec: Decodable { let name: String }
    let childGroups: [String]
    let mainOnly: [String]
    let interactiveOnly: [String]
    let jobTools: [String]
    let signalTools: [String]

    static let shared: IslandToolPolicy? = {
        guard let root = AppPaths.toolsRoot(),
              let data = try? Data(contentsOf: root.appendingPathComponent("runtime/island_policy.json"))
        else { return nil }
        let decoder = JSONDecoder()
        guard var policy = try? decoder.decode(Self.self, from: data) else { return nil }
        var names = Set<String>()
        for group in Set(policy.roles.values.joined()) {
            guard group.hasPrefix("island_") else { return nil }
            let file = String(group.dropFirst("island_".count)) + ".json"
            let path = root.appendingPathComponent("runtime/island_specs").appendingPathComponent(file)
            guard let data = try? Data(contentsOf: path),
                  let specs = try? decoder.decode([Spec].self, from: data),
                  !specs.isEmpty, specs.allSatisfy({ !$0.name.isEmpty && names.insert($0.name).inserted })
            else { return nil }
            policy.tools[group] = specs.map(\.name)
        }
        guard policy.internalTools.allSatisfy({ !names.contains($0.key) && names.contains($0.value) })
        else { return nil }
        return policy
    }()

    func permits(_ tool: String, role: SessionRole, child: Bool, signal: Bool) -> Bool {
        let name = internalTools[tool] ?? tool
        guard let group = tools.first(where: { $0.value.contains(name) })?.key,
              roles[role.rawValue]?.contains(group) == true,
              !signal || signalTools.contains(name),
              !interactiveOnly.contains(name) || role == .research || (!child && (role == .main || role == .side)),
              !mainOnly.contains(name) || role == .main,
              !child || role == .research || childGroups.contains(group),
              role != .job || group != "island_jobs" || jobTools.contains(name)
        else { return false }
        return true
    }
}
