import SwiftUI

/// 标记 Teach 演示生成的 Computer Playbook。
struct ComputerPlaybookBadge: View {
    var body: some View {
        Text("Computer Playbook")
            .font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.blue.opacity(0.12)))
            .foregroundStyle(Color.blue.opacity(0.9))
    }
}

/// 显示技能或 Computer Playbook 的信任状态。
struct TrustBadge: View {
    let trust: String

    var body: some View {
        let (label, color): (String, Color) = {
            switch trust {
            case "verified", "trusted": return ("已验证", .green)
            case "adopted": return ("已采纳", .blue)
            case "skeleton": return ("骨架草稿", .gray)
            default: return ("候选", .orange)
            }
        }()
        Text(label)
            .font(.system(size: 9.5, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color.opacity(0.95))
    }
}
