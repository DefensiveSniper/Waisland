import CoreGraphics
import Foundation

/// 图谱节点的画布几何信息。
struct MemoryGraphNodeGeometry {
    let point: CGPoint
    let radius: CGFloat
}

/// 为只读记忆图谱生成稳定、可重建的同心轨道布局。
enum MemoryGraphLayout {
    /// 根据当前画布尺寸计算“中心 → 分类轨道 → 事实轨道”的节点位置。
    static func resolve(scene: MemoryGraphScene, size: CGSize) -> [String: MemoryGraphNodeGeometry] {
        guard size.width > 0, size.height > 0 else { return [:] }

        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let shortSide = min(size.width, size.height)
        let categoryRadius = max(88, shortSide * 0.22)
        let factRadius = max(158, shortSide * 0.39)
        var result: [String: MemoryGraphNodeGeometry] = [
            MemoryGraphScene.rootID: MemoryGraphNodeGeometry(point: center, radius: 17)
        ]

        let categories = scene.nodes.compactMap { node -> (MemoryGraphNode, MemoryGraphCategory)? in
            guard case let .category(category) = node.kind else { return nil }
            return (node, category)
        }
        guard !categories.isEmpty else { return result }

        for (categoryIndex, pair) in categories.enumerated() {
            let (node, category) = pair
            let baseAngle = -CGFloat.pi / 2
                + CGFloat(categoryIndex) * (2 * CGFloat.pi / CGFloat(categories.count))
            let categoryPoint = polarPoint(center: center, radius: categoryRadius, angle: baseAngle)
            result[node.id] = MemoryGraphNodeGeometry(point: categoryPoint, radius: 10)

            let facts = scene.nodes.filter {
                $0.fact.map { MemoryGraphCategory.resolve($0.category) == category } == true
            }
            let slotsPerRing = 9
            for (factIndex, factNode) in facts.enumerated() {
                let ring = factIndex / slotsPerRing
                let slot = factIndex % slotsPerRing
                let itemsInRing = min(slotsPerRing, facts.count - ring * slotsPerRing)
                let normalized = itemsInRing == 1
                    ? CGFloat.zero
                    : CGFloat(slot) / CGFloat(itemsInRing - 1) - 0.5
                let spread = min(1.05, 0.34 + CGFloat(itemsInRing) * 0.085)
                let jitter = (stableUnit(factNode.id) - 0.5) * 0.10
                let angle = baseAngle + normalized * spread + jitter
                let radius = factRadius + CGFloat(ring) * 50
                    + (stableUnit(factNode.id + "-radius") - 0.5) * 18
                let point = polarPoint(center: center, radius: radius, angle: angle)
                let confidence = factNode.fact?.confidence ?? 0
                result[factNode.id] = MemoryGraphNodeGeometry(
                    point: point,
                    radius: 4.2 + CGFloat(max(0, min(1, confidence))) * 2.8
                )
            }
        }

        return result
    }

    /// 根据圆心、半径和弧度返回极坐标位置。
    private static func polarPoint(center: CGPoint, radius: CGFloat, angle: CGFloat) -> CGPoint {
        CGPoint(x: center.x + cos(angle) * radius,
                y: center.y + sin(angle) * radius)
    }

    /// 使用稳定 FNV-1a 哈希把字符串映射到 0...1，避免布局随进程随机变化。
    private static func stableUnit(_ value: String) -> CGFloat {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return CGFloat(hash % 10_000) / 10_000
    }
}
